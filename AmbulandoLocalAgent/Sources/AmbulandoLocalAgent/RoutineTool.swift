import RoutineStorage
import Foundation

enum RoutineTool: String, CaseIterable {
    case validate = "routine_validate"
    case draft = "routine_draft"
    case propose = "routine_propose"

    static let digest = "687eda7ca74f4dc323fb5510400b199b7c4d39afc58ce043bd33050fa91e724c"
    /// Ambulando App Data v7 (agent definitions over v6). Every v6 Routine table is unchanged; the Routine read profile stays 6.
    static let agentsDigest = "2ab2003e2a4ec6eca74598be63bf9f889925e124aa3c52f420fb3e6860a163f9"
    /// Reviewed Ambulando manifests this host may name in device-signed requests. A successor is added only with its
    /// reviewed canonical digest; v6 stays accepted.
    static let acceptedDigests: Set<String> = [digest, agentsDigest, StepChunks.digest, RemoteAgentStorage.digest]
    /// Installed storage this host reads Routines behind: v6 itself, or v7 which keeps the v6 read profile.
    static let storages: [String: String] = ["6": digest, "7": agentsDigest, "8": StepChunks.digest, "9": RemoteAgentStorage.digest]

    static func verifyProfile(_ profile: RoutineObject) throws {
        guard profile["contract"] as? String == "app-data-v5", profile["app_slug"] as? String == "ambulando",
            profile["ready"] as? Bool == true, profile["manifest_version"] as? String == "6",
            let storage = profile["storage_manifest_version"] as? String, let storageSha = storages[storage],
            profile["manifest_sha256"] as? String == digest,
            profile["storage_manifest_sha256"] as? String == storageSha,
            let read = profile["read_profile"] as? RoutineObject, read["verified"] as? Bool == true,
            read["version"] as? String == "6",
            read["selection"] as? String == "x-nstack-app-data-manifest-version",
            let features = profile["features"] as? [String], features.contains("atomic_batch"),
            features.contains("channel_approval_v1"), let tables = profile["tables"] as? [RoutineObject]
        else { throw RoutineError.profileUnavailable }
        for table in [
            "routines", "routine_versions", "routine_steps", "routine_triggers", "routine_editions",
            "routine_assignments", "routine_decisions",
        ] {
            let entries = tables.filter { $0["name"] as? String == table }
            guard entries.count == 1, let binding = entries.first?["binding"] as? RoutineObject,
                binding["verified"] as? Bool == true, binding["state"] as? String == "active"
            else { throw RoutineError.profileUnavailable }
        }
    }
}

extension LocalAgentHostEngine {
    func routineTools(_ job: LocalAgentJob) throws -> (@Sendable (String, RoutineObject) async throws -> String)? {
        guard job.kind == "chat", !job.bindingId.isEmpty, let raw = try db.getJobTriggerJSON(job.id),
            let trigger = try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8)),
            let channel = trigger["channel_id"], isLowercaseUUID(channel),
            let binding = try db.listBindings().first(where: { $0.id == job.bindingId && $0.enabled })
        else { return nil }
        return { [db, nstackClient, capacity] name, input in
            guard let tool = RoutineTool(rawValue: name) else { throw RoutineError.unsupportedAuthority }
            let data = try JSONSerialization.data(withJSONObject: input)
            return try await nstackClient.authorRoutine(tool, data: data, binding: binding, channel: channel, defaults: capacity.settings) {
                guard try db.getJob(job.id)?.status == "running",
                    let live = try db.listBindings().first(where: { $0.id == job.bindingId })
                else { return false }
                return live.enabled && live.origin == binding.origin && live.appNpub == binding.appNpub
                    && live.agentNpub == binding.agentNpub && live.workspaceId == binding.workspaceId
                    && live.trustedAuthors == binding.trustedAuthors
            }
        }
    }
}
