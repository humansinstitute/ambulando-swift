import Foundation
#if canImport(AmbulandoCore)
import AmbulandoCore
#endif

@main struct CheckSocialPlanner {
    static func main() async throws {
        typealias P = PrivateRowsPolicy
        let file = "5021376c-49f8-48f4-abfa-e52dca7ef2b2"
        let channel = "aa17d938-ce69-4563-a5bf-72e6b2bc8491"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archives = try CommandLine.arguments.dropFirst().map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
        let current = try PrivatePackage(archives[1])
        let old = try PrivatePackage(archives[0])
        precondition(old.digest == "c458cba905d39cbf9bd604ece9c17c920f77b51b7b8c06d72bec5ac2d263d94e")
        func approved(_ id: String, _ source: String, _ rev: Int, _ digest: String,
                      origin: String = P.server, workspace: String = P.workspace, routing: String = P.routing) -> String? {
            P.approvedApp(current.manifest, origin: origin, workspaceID: workspace, app: routing,
                          fileID: id, channel: source, revision: rev, digest: digest)
        }
        var corrupted = archives[1]
        corrupted[corrupted.count / 2] ^= 1
        precondition((try? PrivatePackage(corrupted)) == nil)
        let hash = current.digest
        for manifest in [
            SiteManifest(version: 1, name: "Tracker", alias: "tracker.ambulando", origins: [P.server]),
            SiteManifest(version: 1, name: "Social Planner", alias: "other.ambulando", origins: [P.server]),
            SiteManifest(version: 1, name: "Social Planner", alias: "socialplan.ambulando",
                         origins: [P.server, "https://other.invalid"])
        ] {
            precondition(P.approvedApp(manifest, origin: P.server, workspaceID: P.workspace, app: P.routing,
                                       fileID: file, channel: channel, revision: 9, digest: hash) == nil)
        }
        precondition(approved(file, channel, 9, hash) == P.planner && current.iconPNG != nil)
        precondition(approved("", channel, 9, hash) == nil && approved(file, "", 9, hash) == nil)
        precondition(approved(file, channel, 5, hash) == nil && approved(file, channel, 9, old.digest) == nil)
        precondition(approved(file, channel, 9, hash, origin: P.server + ".invalid") == nil)
        precondition(approved(file, channel, 9, hash, workspace: "") == nil)
        precondition(approved(file, channel, 9, hash, routing: P.planner) == nil)
        let base = P.root + "/apps/" + P.planner
        precondition(P.allows(P.root + "/me", method: "GET", approvedApp: P.planner))
        precondition(P.allows(base + "/registration", method: "GET", approvedApp: P.planner))
        for route in ["/registration", "/rows-v1/records/policy"] {
            precondition(!P.allows(base + route, method: "POST", approvedApp: P.planner))
            precondition(P.allows(P.namespace + route, method: "POST", approvedApp: P.dataApp))
        }
        for operation in ["status","query","mutate"] {
            let path = P.root + "/apps/" + P.planner + "/rows-v1/records/" + operation
            precondition(P.allows(path, method: "POST", approvedApp: P.planner))
            precondition(!P.allows(path, method: "POST", approvedApp: P.dataApp))
            precondition(!P.allows(path, method: "GET", approvedApp: P.planner))
            for bad in [path + "?x", path + "/../query", path.replacingOccurrences(of: P.planner, with: P.dataApp)] {
                precondition(!P.allows(bad, method: "POST", approvedApp: P.planner))
            }
        }
        for upgrade in [false, true] {
            let store = NSiteInstallStore(root: root.appendingPathComponent(String(upgrade)))
            var previous: NSiteInstallation?
            for i in (upgrade ? 0 : 1)...1 {
                let package = i == 0 ? old : current
                let manifest = package.manifest
                let item = NSiteInstallation(scope: String(repeating: "a", count: 64), workspaceID: P.workspace,
                    fileID: file, channelID: channel, sourceScopeID: nil, name: manifest.name, alias: manifest.alias,
                    origins: manifest.origins, revision: i == 0 ? 5 : 9, sha256: package.digest, sizeBytes: archives[i].count,
                    objectID: nil, versionID: nil, installationNonce: UUID())
                let decision = try await store.commit(item, archive: archives[i], replacing: previous)
                precondition(decision == (previous == nil ? .install : .update))
                let bytes = try await store.archive(item)
                precondition(bytes == archives[i])
                previous = item
            }
        }
        print("PASS fresh, upgrade, archive readback, profile and route isolation")
    }
}
