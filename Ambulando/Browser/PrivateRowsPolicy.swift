import Foundation

/// Tracker's v1 package predates manifest data namespaces. This compatibility
/// profile narrows the user's explicit approval to the published rows contract.
/// The data app is distinct from the workspace app that routes the request.
enum PrivateRowsPolicy {
    static let server = "https://sb4.otherstuff.studio"
    static let workspace = "2e5caefd-dd65-45d2-b747-ee874e8e5fc9"
    static let routing = "npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5"
    static let dataApp = "npub18f7pf305wgm0q6w3w98v7h3yp6tkgav0jg89a8rg2zkd5ujee84stqcq5d"
    static let root = server + "/api/v4/flightdeck-pg/workspaces/" + workspace
    static let namespace = root + "/apps/" + dataApp

    static func supports(_ manifest: SiteManifest, origin: String, workspaceID: String, app: String) -> Bool {
        manifest.valid && manifest.alias == "tracker.ambulando" && manifest.name == "Tracker" &&
        manifest.origins == [server] && origin == server && workspaceID == workspace && app == routing
    }

    static func allows(_ target: String, method: String) -> Bool {
        switch method {
        case "GET": return target == root + "/me" || target == namespace + "/registration"
        case "POST":
            return target == namespace + "/registration" ||
                ["status","policy","query","mutate"].contains { target == namespace + "/rows-v1/records/" + $0 }
        default: return false
        }
    }
}
