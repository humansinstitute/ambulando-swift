import RoutineStorage
import Foundation

/// Sol channelRoutinesDeclaration (418f3b9) over the shipped v5, with version 6.
/// This is a local candidate. Only an explicit owner action can stage it.
enum RoutinesSchema {
    static let digest = "687eda7ca74f4dc323fb5510400b199b7c4d39afc58ce043bd33050fa91e724c"
    static let storage = TypedInboxInstallBase(version: 6, sha256: digest)
    static let base = TypedInboxInstallBase(version: 5, sha256: TypedChiefOfStaffPackage.reviewedVersion5Sha256)
    /// Installed storage that keeps every v6 Routine table unchanged behind the v6 read profile: v6 itself and its v7 successor.
    static var storages: [TypedInboxInstallBase] { [storage, AgentsSchema.storage, StepSchema.storage, RemoteReview.storage, .init(version: 10, sha256: LocalRoutineStorage.digest), .init(version: 11, sha256: QuickDataStorage.digest), .init(version: 12, sha256: QuickDataStorage.historyDigest)] }
    static let profile: TypedInboxPackage.Profile? = {
        guard let url = Bundle.module.url(forResource: "ambulando-routines-v6", withExtension: "json"),
              let manifest = try? CoreJSON.parse(Data(contentsOf: url)),
              manifest["version"]?.number == 6,
              (try? SHA256Hex.of(manifest.manifestCanonicalData())) == digest else { return nil }
        return .init(version: 6, sha256: digest, base: base, manifest: manifest)
    }()

    static func summary(_ candidate: TypedInboxPackage.Profile, over prior: TypedInboxPackage.Profile) -> TypedInboxReviewSummary {
        let old = Set(prior.manifest["tables"]!.fields!.keys)
        let added = Set(candidate.manifest["tables"]!.fields!.keys).subtracting(old)
        let verbs = candidate.manifest["verbs"]!.fields!.filter { prior.manifest["verbs"]?[$0.key] == nil }
        return .init(version: candidate.version, sha256: candidate.sha256, baseVersion: prior.version, baseSha256: prior.sha256,
                     addedTables: added.sorted(), preservedTables: old.sorted(), verbs: verbs.compactMapValues(\.text),
                     ownerPermissions: [], chiefOfStaffPermissions: [])
    }

    struct Failure: LocalizedError {
        let code: String
        var errorDescription: String? {
            return "Routines approval was not confirmed (\(code)). Check the installed version before retrying."
        }
    }

    /// Stages exactly `candidate` over exactly its reviewed base (`prior`), approves that checksum and reads it back.
    static func approve(client: TowerClient, path: String, prior: TypedInboxPackage.Profile,
                        candidate: TypedInboxPackage.Profile? = profile) async throws {
        guard let profile = candidate, prior.version == profile.base.version, prior.sha256 == profile.base.sha256,
              profile == RoutinesSchema.profile || profile == AgentsSchema.profile || profile == StepSchema.profile || profile == RemoteAgentsSchema.profile || profile == LocalRoutinesSchema.profile || profile == QuickDataSchema.profile || profile == QuickDataSchema.history else { throw Failure(code: "unreviewed_base") }
        let digest = profile.sha256
        try await client.withTypedScope {
            func exchange(_ method: String, _ suffix: String, _ body: CoreJSON? = nil, read: String? = nil) async throws -> CoreJSON {
                let r = try await client.exchange(method: method, path: path + suffix, appNpub: nil,
                                                  jsonBody: try body?.canonicalData(), appDataManifestVersion: read)
                let result = try? CoreJSON.parse(r.body)
                guard (200...299).contains(r.status), let result else {
                    throw Failure(code: result?["code"]?.text ?? "http_\(r.status)")
                }
                return result
            }
            func verify(_ p: TypedInboxPackage.Profile) async throws {
                let result = try await exchange("GET", "/capabilities", read: String(p.version))
                let storage = TypedInboxInstallBase(version: p.version, sha256: p.sha256)
                guard let tables = p.manifest["tables"]?.fields, !tables.isEmpty,
                      result.verifiesTypedProfile(p, storage: storage, required: Array(tables.keys)) else {
                    throw Failure(code: "unverified_v\(p.version)")
                }
            }
            func matches(_ result: CoreJSON) -> Bool {
                (result["manifest_version"]?.number ?? result["manifest_version"]?.text.flatMap(Int64.init)) == profile.version &&
                    result["checksum"]?.text == digest
            }
            func stagedCandidate() async throws -> Bool {
                let result = try await exchange("GET", "/manifests")
                let present = result["all_head"]?.number == profile.version
                let head = present ? profile.version : prior.version
                let expected: CoreJSON = present ? .array([.object([
                    "manifest_version": .integer(profile.version), "checksum": .string(digest)
                ])]) : .array([])
                guard result["approved_head"]?.number == prior.version, result["all_head"]?.number == head,
                      result["next_after_version"] == .null, result["staged"] == expected else {
                    throw Failure(code: "staged_manifest_mismatch")
                }
                return present
            }
            if profile.version >= 10 {
                let current = try await exchange("GET", "/capabilities")
                if current["storage_manifest_sha256"]?.text == digest {
                    try await verify(profile)
                    return
                }
            }
            try await verify(prior)
            let resume = profile.version >= 10 ? try await stagedCandidate() : false
            if !resume {
                let staged = try await exchange("PUT", "/manifest", TypedInboxApproval.stageBody(profile))
                guard matches(staged), let approved = staged["approved"]?.flag else { throw Failure(code: "stage_mismatch") }
                if approved { return try await verify(profile) }
            }
            try await verify(prior)
            if profile.version >= 10, try await !stagedCandidate() { throw Failure(code: "missing_stage") }
            do {
                let result = try await exchange("POST", "/manifest/approve",
                    .object(["manifest_version": .integer(profile.version), "manifest_sha256": .string(digest)]))
                guard matches(result), result["approved"]?.flag == true else { throw Failure(code: "approval_mismatch") }
            }
            try await verify(profile)
        }
    }
}

enum StepSchema {
    static let storage = TypedInboxInstallBase(version: 8, sha256: StepChunks.digest)
    static let profile: TypedInboxPackage.Profile? = {
        guard let url = Bundle.module.url(forResource: "ambulando-routine-step-data-v8", withExtension: "json"),
              let manifest = try? CoreJSON.parse(Data(contentsOf: url)), manifest["version"]?.number == 8,
              (try? SHA256Hex.of(manifest.manifestCanonicalData())) == StepChunks.digest else { return nil }
        return .init(version: 8, sha256: StepChunks.digest, base: AgentsSchema.storage, manifest: manifest)
    }()
}

/// Sol e85cefe, release-9.json. Only the reviewed storage 8 can precede this release.
enum RemoteAgentsSchema {
    static let profile: TypedInboxPackage.Profile? = {
        guard let prior = StepSchema.profile,
              let url = Bundle.module.url(forResource: "ambulando-remote-agents-v9", withExtension: "json"),
              let release = try? CoreJSON.parse(Data(contentsOf: url)),
              release["manifest_version"]?.number == 9, release["manifest_sha256"]?.text == RemoteReview.digest,
              release["install_from"] == .array([.object(["manifest_version": .integer(prior.version),
                                                         "manifest_sha256": .string(prior.sha256)])]),
              let manifest = release["manifest"], manifest["version"]?.number == 9,
              (try? SHA256Hex.of(manifest.manifestCanonicalData())) == RemoteReview.digest else { return nil }
        return .init(version: 9, sha256: RemoteReview.digest, base: StepSchema.storage, manifest: manifest)
    }()
}

enum LocalRoutinesSchema {
    static let profile: TypedInboxPackage.Profile? = {
        guard let url = Bundle.module.url(forResource: "ambulando-local-routines-v10", withExtension: "json"),
              let manifest = try? CoreJSON.parse(Data(contentsOf: url)),
              manifest["version"]?.number == 10,
              (try? SHA256Hex.of(manifest.manifestCanonicalData())) == LocalRoutineStorage.digest else { return nil }
        return .init(version: 10, sha256: LocalRoutineStorage.digest, base: RemoteReview.storage, manifest: manifest)
    }()
}

enum QuickDataSchema {
    static let history: TypedInboxPackage.Profile? = {
        guard let prior = profile, var root = prior.manifest.fields,
              var tables = root["tables"]?.fields else { return nil }
        for name in ["quick_data_values", "quick_data_responses"] {
            guard var table = tables[name]?.fields else { return nil }
            table["revision_history"] = .bool(true)
            tables[name] = .object(table)
        }
        root["tables"] = .object(tables)
        root["version"] = .integer(12)
        let manifest = CoreJSON.object(root)
        guard (try? SHA256Hex.of(manifest.manifestCanonicalData())) == QuickDataStorage.historyDigest else { return nil }
        return .init(version: 12, sha256: QuickDataStorage.historyDigest,
                     base: .init(version: prior.version, sha256: prior.sha256), manifest: manifest)
    }()

    static let profile: TypedInboxPackage.Profile? = {
        guard let prior = LocalRoutinesSchema.profile,
              let url = Bundle.module.url(forResource: "ambulando-quick-data-v11", withExtension: "json"),
              let release = try? CoreJSON.parse(Data(contentsOf: url)),
              release["manifest_version"]?.number == 11, release["manifest_sha256"]?.text == QuickDataStorage.digest,
              release["install_from"] == .array([.object(["manifest_version": .integer(prior.version),
                                                         "manifest_sha256": .string(prior.sha256)])]),
              let manifest = release["manifest"], manifest["version"]?.number == 11,
              (try? SHA256Hex.of(manifest.manifestCanonicalData())) == QuickDataStorage.digest else { return nil }
        return .init(version: 11, sha256: QuickDataStorage.digest, base: .init(version: prior.version, sha256: prior.sha256), manifest: manifest)
    }()
}
