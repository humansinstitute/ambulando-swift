import Foundation

/// Ambulando App Data storage 7 (sol d717f5a, frozen): owner-private agent grants, machine offers, editions, status and routine
/// trigger consents over exactly storage 6. Purely additive with no new verb: every earlier table and verb is byte for byte the
/// same, so v6 readers keep their read profile. A local candidate until the owner explicitly approves it.
public enum AgentsSchema {
    public static let digest = "2ab2003e2a4ec6eca74598be63bf9f889925e124aa3c52f420fb3e6860a163f9"
    static let storage = TypedInboxInstallBase(version: 7, sha256: digest)
    static var base: TypedInboxInstallBase { RoutinesSchema.storage }
    static let tables = ["agent_grants", "agent_machines", "agent_editions", "agent_status", "routine_trigger_consents"]
    static let profile: TypedInboxPackage.Profile? = {
        guard let url = Bundle.module.url(forResource: "ambulando-agents-v7", withExtension: "json"),
              let manifest = try? CoreJSON.parse(Data(contentsOf: url)),
              manifest["version"]?.number == 7,
              (try? SHA256Hex.of(manifest.manifestCanonicalData())) == digest else { return nil }
        return .init(version: 7, sha256: digest, base: base, manifest: manifest)
    }()
}

extension CoreJSON {
    /// The v6 Routine read profile behind either reviewed storage that keeps it (v6, or v7 after the owner approves agents).
    func verifiesRoutineProfile(_ profile: TypedInboxPackage.Profile, required: [String]) -> Bool {
        RoutinesSchema.storages.contains { verifiesTypedProfile(profile, storage: $0, required: required) }
    }
}
