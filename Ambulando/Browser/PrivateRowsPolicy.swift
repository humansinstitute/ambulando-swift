import Foundation

/// V1 manifests lack data namespaces. Bind each supported package to its rows contract.
/// The data app is distinct from the workspace app that routes the request.
enum PrivateRowsPolicy {
    static let server = "https://sb4.otherstuff.studio"
    static let workspace = "2e5caefd-dd65-45d2-b747-ee874e8e5fc9"
    static let routing = "npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5"
    static let dataApp = "npub18f7pf305wgm0q6w3w98v7h3yp6tkgav0jg89a8rg2zkd5ujee84stqcq5d"
    static let root = server + "/api/v4/flightdeck-pg/workspaces/" + workspace
    static let namespace = root + "/apps/" + dataApp

    static let plannerFile = "5021376c-49f8-48f4-abfa-e52dca7ef2b2"
    static let planner = "npub1p0h5w4zs7atpj0rgsuap4zx0jzvnxgnpl3fq8w95qpaflunqevtsdtld75"

    // Resolve only from verified File metadata and the digest of the parsed bytes.
    static func approvedApp(_ manifest: SiteManifest, origin: String, workspaceID: String, app: String,
                            fileID: String, channel: String, revision: Int, digest: String) -> String? {
        guard manifest.valid, manifest.origins == [server], origin == server,
              workspaceID == workspace, app == routing else { return nil }
        if manifest.alias == "socialplan.ambulando", manifest.name == "Social Planner",
           fileID == plannerFile, channel == "aa17d938-ce69-4563-a5bf-72e6b2bc8491",
           revision == 9, digest == "8733dd17c1f5e439d6b9c7b7332d247fc5d696042db84af6d034974e45a4fb9f" {
            return planner
        }
        return fileID != plannerFile && manifest.alias == "tracker.ambulando" && manifest.name == "Tracker" ? dataApp : nil
    }

    static func allows(_ target: String, method: String, approvedApp: String) -> Bool {
        guard approvedApp == planner || approvedApp == dataApp else { return false }
        let namespace = root + "/apps/" + approvedApp
        switch method {
        case "GET": return target == root + "/me" || target == namespace + "/registration"
        case "POST":
            // Planner uses an existing registration and schema. Only Tracker provisions them.
            if target == namespace + "/registration" || target == namespace + "/rows-v1/records/policy" {
                return approvedApp == dataApp
            }
            return ["status","query","mutate"].contains { target == namespace + "/rows-v1/records/" + $0 }
        default: return false
        }
    }
}
