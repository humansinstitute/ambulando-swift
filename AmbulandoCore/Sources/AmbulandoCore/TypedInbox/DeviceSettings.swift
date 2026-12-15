#if os(macOS)
import Foundation

extension TypedInboxRuntime {
    /// Only the installation's actor-keyed device row. Require a verified v6
    /// read profile even when the same workspace also serves older clients.
    public func deviceSettings(id: String, name: String, expected: Int64 = 0,
                               changes: CoreJSON? = nil) async throws -> CoreJSON? {
        let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
        let tables = TypedInboxTables(client: client, workspaceId: boundary.workspaceId,
                                      appNpub: boundary.appNpub, profileVersion: 6, allowed: ["devices"])
        return try await Self.deviceSettings(tables: tables, id: id, name: name, expected: expected, changes: changes)
    }

    static func deviceSettings(tables: TypedInboxTables, id: String, name: String,
                               expected: Int64, changes: CoreJSON?) async throws -> CoreJSON? {
        let client = tables.client
        return try await client.withTypedScope {
            guard let profile = RoutinesSchema.profile, UUID(uuidString: id) != nil else {
                throw FreshCoreError("device_unavailable")
            }
            let response = try await client.exchange(method: "GET", path: tables.base + "/capabilities",
                                                     appNpub: nil, jsonBody: nil, appDataManifestVersion: "6")
            guard response.status == 200, try CoreJSON.parse(response.body).verifiesTypedProfile(
                profile, storage: RoutinesSchema.storage, required: ["devices"]) else {
                throw FreshCoreError("device_profile_unverified")
            }
            if let changes {
                let op = try Self.deviceWrite(id: id, name: name, expected: expected, changes: changes)
                guard case .committed = try await tables.write(op, mutationId: UUID().uuidString.lowercased()) else {
                    throw FreshCoreError("device_write_unconfirmed")
                }
            }
            let row = try await tables.read("devices", id)
            if row == nil && changes == nil { return nil }
            guard let row, row["id"]?.text == id, row["platform"]?.text == "macOS",
                  row["deleted_at"]?.text == nil,
                  let revision = PersonalInboxProtocol.flexibleInt64(row["row_version"]), revision > expected,
                  changes?.fields?.allSatisfy({ row[$0.key] == $0.value }) ?? true else {
                throw FreshCoreError("device_readback_unconfirmed")
            }
            return row
        }
    }

    static func deviceWrite(id: String, name: String, expected: Int64, changes: CoreJSON) throws -> TypedRowOp {
        let keys: Set<String> = ["max_agent_jobs", "max_function_jobs", "reserved_interactive",
                                 "max_queued_jobs", "max_runs_per_routine", "missed_schedule"]
        guard expected >= 0, var fields = changes.fields, Set(fields.keys) == keys,
              keys.subtracting(["missed_schedule", "reserved_interactive"]).allSatisfy({
                  (1...Int64(Int32.max)).contains(fields[$0]?.number ?? 0)
              }), let reserved = fields["reserved_interactive"]?.number, reserved >= 0,
              reserved < (fields["max_agent_jobs"]?.number ?? 0),
              ["catch_up_once", "skip", "catch_up_all"].contains(fields["missed_schedule"]?.text ?? "") else {
            throw FreshCoreError("invalid_device_settings")
        }
        if expected == 0 {
            fields["name"] = .string(String(name.prefix(128)))
            fields["platform"] = .string("macOS")
        }
        return TypedRowOp("devices", id, expected == 0 ? "insert" : "update", String(expected), .object(fields))
    }
}
#endif
