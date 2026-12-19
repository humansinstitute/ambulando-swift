import Foundation

/// Tower routes behind the Context Tree, Canvas, agents, Toolbox and personal pins, read from `tower/src/routes/context-tree.ts`
/// and `routes/flightdeck-pg.ts`. All are existing typed `/api/v4/flightdeck-pg` routes with NIP-98 auth; no new
/// contract is assumed. Paths are built only from validated UUIDs, and every row must belong to the requested
/// workspace (and scope, canvas or channel) before it is returned for materialisation.
extension TowerAPI {
    /// Pages a cursor route (`limit ≤ 200`, opaque `next_cursor`) to its end, refusing a repeated cursor.
    private func cursorPages(_ path: String, appNpub: String, key: String, extra: [URLQueryItem] = [], maxPages: Int = 20) async throws -> [[String: Any]] {
        var rows: [[String: Any]] = []
        var cursor: String?
        var seen = Set<String>()
        for _ in 0..<maxPages {
            var query = [URLQueryItem(name: "limit", value: "200")] + extra
            if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
            let o = try object(try await client.request(path: path, query: query, appNpub: appNpub), key)
            guard let page = o[key] as? [[String: Any]] else { throw TowerError.malformed(key) }
            rows += page
            guard let next = o["next_cursor"] as? String, !next.isEmpty else { return rows }
            guard seen.insert(next).inserted else { throw TowerError.malformed("\(key) cursor") }
            cursor = next
        }
        throw TowerError.listLimitReached(key)
    }

    // MARK: Context Tree

    public func contextComponents(workspaceId: String, appNpub: String, scopeId: String) async throws -> [ContextComponentRecord] {
        let path = try Self.base(workspaceId) + "/scopes/" + Self.uuid(scopeId) + "/context/components"
        let rows = try await cursorPages(path, appNpub: appNpub, key: "components")
        let components = try rows.map { try ContextComponentRecord(raw: rawJSON($0)) }
        guard components.allSatisfy({ $0.workspaceId == workspaceId && $0.scopeId == scopeId.lowercased() }) else { throw TowerError.malformed("context components") }
        return components
    }

    public func contextReferences(workspaceId: String, appNpub: String, scopeId: String, componentId: String) async throws -> [ContextReferenceRecord] {
        let path = try Self.base(workspaceId) + "/scopes/" + Self.uuid(scopeId) + "/context/components/" + Self.uuid(componentId) + "/references"
        let rows = try await cursorPages(path, appNpub: appNpub, key: "references")
        let references = try rows.map { try ContextReferenceRecord(raw: rawJSON($0)) }
        guard references.allSatisfy({ $0.workspaceId == workspaceId && $0.scopeId == scopeId.lowercased() && $0.componentId == componentId.lowercased() }) else {
            throw TowerError.malformed("context references")
        }
        return references
    }

    // MARK: Canvas

    /// The canvases visible to this viewer, in the viewer's order. Tower returns the complete list in one response.
    public func canvases(workspaceId: String, appNpub: String) async throws -> [CanvasRecord] {
        let o = try object(try await client.request(path: try Self.base(workspaceId) + "/canvases", appNpub: appNpub), "canvases")
        guard lowerUUID(o["workspace_id"] as? String) == workspaceId, o["complete"] as? Bool == true,
              let rows = o["canvases"] as? [[String: Any]] else { throw TowerError.malformed("canvases") }
        return try rows.map { try CanvasRecord(raw: rawJSON($0), workspaceId: workspaceId) }
    }

    /// One canvas snapshot: the definition, viewer-authorized naplets (denied ones carry only their frame) and elements.
    public func canvasSnapshot(workspaceId: String, appNpub: String, canvasId: String) async throws -> (canvas: CanvasRecord, snapshot: CanvasSnapshotRecord) {
        let o = try object(try await client.request(path: try Self.base(workspaceId) + "/canvases/" + Self.uuid(canvasId) + "/snapshot", appNpub: appNpub), "canvas snapshot")
        guard lowerUUID(o["workspace_id"] as? String) == workspaceId, o["complete"] as? Bool == true, let row = o["canvas"] as? [String: Any],
              let naplets = o["naplets"] as? [[String: Any]], let elements = o["elements"] as? [[String: Any]] else { throw TowerError.malformed("canvas snapshot") }
        let canvas = try CanvasRecord(raw: rawJSON(row), workspaceId: workspaceId)
        guard canvas.id == canvasId.lowercased() else { throw TowerError.malformed("canvas snapshot") }
        let bytes = try rawJSON(["naplets": naplets, "elements": elements])
        _ = try CanvasScene.parse(bytes)   // refuse a snapshot beyond the bounds before it is stored
        return (canvas, CanvasSnapshotRecord(workspaceId: workspaceId, canvasId: canvas.id, canvasRowVersion: canvas.rowVersion, bytes: bytes,
                                             fetchedAt: ISO8601DateFormatter.tower.string(from: Date())))
    }

    /// The HTML of an HTML naplet (web content), as Tower resolves it for this viewer.
    public func napletHTML(workspaceId: String, appNpub: String, canvasId: String, napletId: String) async throws -> (title: String, html: String) {
        if let services = client.coreServices {
            try services.require(workspace: workspaceId, app: appNpub)
            _ = try await services.app.read(table: "canvases", key: canvasId)
            let element = try await services.app.read(table: "canvas_elements", key: napletId)
            guard element.row["canvas_id"]?.text == canvasId, element.row["source_type"]?.text == "html", let file = element.row["source_record_id"]?.text else { throw FreshCoreError("canvas_html_binding_mismatch") }
            let payload = try await freshHTMLPayload(services, file: file, requested: element.row["source_version_id"]?.text)
            let head = try await services.app.read(table: "files", key: file)
            return (head.row["display_name"]?.text ?? "HTML", payload.html)
        }
        let path = try Self.base(workspaceId) + "/canvases/" + Self.uuid(canvasId) + "/naplets/" + Self.uuid(napletId) + "/html"
        let o = try object(try await client.request(path: path, appNpub: appNpub), "HTML naplet")
        guard lowerUUID(o["workspace_id"] as? String) == workspaceId, lowerUUID(o["naplet_id"] as? String) == napletId.lowercased(),
              let content = o["content"] as? [String: Any], let html = content["html"] as? String else { throw TowerError.malformed("HTML naplet") }
        return ((o["title"] as? String) ?? "HTML", try await hydratedArtefactHTML(html, content: content, workspaceId: workspaceId, appNpub: appNpub))
    }

    /// The exact bytes of one board version, verified against the sha256 Tower projected for the naplet.
    public func boardScene(workspaceId: String, appNpub: String, board: BoardReference) async throws -> BoardSceneRecord {
        guard board.sizeBytes <= ExcalidrawScene.maxBytes else { throw ExcalidrawScene.ParseError.tooLarge }
        let path = try Self.base(workspaceId) + "/files/" + Self.uuid(board.fileId) + "/versions/" + Self.uuid(board.versionId) + "/object"
        let bytes = try await client.request(path: path, appNpub: appNpub)
        guard bytes.count <= ExcalidrawScene.maxBytes else { throw ExcalidrawScene.ParseError.tooLarge }
        guard SHA256Hex.of(bytes) == board.sha256 else { throw DocumentBodyError.integrity }
        return BoardSceneRecord(workspaceId: workspaceId, fileId: board.fileId, versionId: board.versionId, sha256: board.sha256, bytes: bytes,
                                fetchedAt: ISO8601DateFormatter.tower.string(from: Date()))
    }

    // MARK: Agents

    public func workspaceAgents(workspaceId: String, appNpub: String) async throws -> [WorkspaceAgentRecord] {
        let o = try object(try await client.request(path: try Self.base(workspaceId) + "/workspace-agents", appNpub: appNpub), "workspace agents")
        guard let rows = o["workspace_agents"] as? [[String: Any]] else { throw TowerError.malformed("workspace agents") }
        let agents = rows.compactMap { try? WorkspaceAgentRecord(raw: rawJSON($0)) }
        guard agents.allSatisfy({ $0.workspaceId == workspaceId }) else { throw TowerError.malformed("workspace agents") }
        return agents
    }

    /// Tower's materialised user-visible activity for one channel: the newest page (no commentary history).
    public static let agentActivityPage = 50
    /// Commentary entries read per lifecycle for an open conversation, and per recovery page.
    public static let agentCommentaryPage = 20

    /// One `GET agent-activities` response: lifecycles, the commentary entries returned with them, the continuation of
    /// a delivery-cursor recovery, and Tower's clock at the response (`server_time`, else the `Date` header).
    public struct AgentActivityPage: Sendable {
        public var activities: [AgentActivityRecord] = []
        public var commentary: [AgentCommentaryEntry] = []
        /// Per activity row: `commentary_next_cursor` (more entries after a delivery-cursor page) .
        public var nextCommentaryCursor: [String: String] = [:]
        public var serverTime: Date?
        public init() {}
    }

    /// The channel's newest lifecycles (`history_limit=0`).
    public func agentActivities(workspaceId: String, appNpub: String, channelId: String) async throws -> [AgentActivityRecord] {
        try await agentActivityPage(workspaceId: workspaceId, appNpub: appNpub, channelId: channelId).activities
    }

    /// `GET agent-activities` for a channel, optionally one thread (with its newest `historyLimit` public entries per
    /// lifecycle) or one activity's entries after a saved delivery cursor. Every row and entry must belong to the
    /// requested workspace, channel and thread before it is returned.
    public func agentActivityPage(workspaceId: String, appNpub: String, channelId: String, threadId: String? = nil, historyLimit: Int = 0,
                                  activityId: String? = nil, afterCommentaryCursor: String? = nil, limit: Int = TowerAPI.agentActivityPage) async throws -> AgentActivityPage {
        var query = [URLQueryItem(name: "channel_id", value: try Self.uuid(channelId))]
        if let threadId { query.append(URLQueryItem(name: "thread_id", value: try Self.uuid(threadId))) }
        query.append(URLQueryItem(name: "history_limit", value: String(min(max(historyLimit, 0), 200))))
        if let activityId {
            guard !activityId.isEmpty, activityId.count <= 255 else { throw TowerError.malformed("agent activity id") }
            query.append(URLQueryItem(name: "activity_id", value: activityId))
        }
        if let afterCommentaryCursor {
            guard activityId != nil, AgentCommentaryEntry.validCursor(afterCommentaryCursor) else { throw TowerError.malformed("commentary cursor") }
            query.append(URLQueryItem(name: "after_commentary_cursor", value: afterCommentaryCursor))
        }
        query.append(URLQueryItem(name: "limit", value: String(min(max(limit, 1), 200))))
        let response = try await client.requestTimed(path: try Self.base(workspaceId) + "/agent-activities", query: query, appNpub: appNpub)
        let o = try object(response.data, "agent activity")
        guard let rows = o["agent_activities"] as? [[String: Any]] else { throw TowerError.malformed("agent activity") }
        var page = AgentActivityPage()
        if let text = o["server_time"] as? String, let time = AgentActivityRecord.time(text) {
            page.serverTime = time
            ServerClock.shared.observe(origin: client.origin.description, serverTime: time, roundTrip: response.roundTrip, resolution: 0.001)
        } else if let date = response.serverDate {
            page.serverTime = date
            ServerClock.shared.observe(origin: client.origin.description, serverTime: date, roundTrip: response.roundTrip, resolution: 1)
        }
        let channel = channelId.lowercased(), thread = threadId?.lowercased()
        for row in rows {
            // Rows that are not user-visible or lack an activity id are skipped, as in sol `mapPgAgentActivity`.
            guard let activity = try? AgentActivityRecord(raw: rawJSON(row)) else { continue }
            guard activity.workspaceId == workspaceId, activity.channelId == channel, thread == nil || activity.threadId == thread,
                  activityId == nil || activity.activityId == activityId else { throw TowerError.malformed("agent activity") }
            page.activities.append(activity)
            for entry in (row["commentary_history"] as? [[String: Any]]) ?? [] {
                if let parsed = AgentCommentaryEntry(json: entry, activity: activity) { page.commentary.append(parsed) }
            }
            if let next = row["commentary_next_cursor"] as? String, AgentCommentaryEntry.validCursor(next) { page.nextCommentaryCursor[activity.id] = next }
        }
        return page
    }

    // MARK: Toolbox

    /// Tower caps this list at 200 and returns no continuation (`next_cursor: null`, `parseLimit`). A full page may
    /// therefore be incomplete: it is reported as such and never used to remove local rows.
    public static let personalWappLimit = 200

    public func personalWapps(workspaceId: String, appNpub: String) async throws -> (wapps: [PersonalWappRecord], complete: Bool) {
        #if os(macOS)
        let combined = try await listingPage(workspaceId: workspaceId, appNpub: appNpub, archived: true)
        // Archived rows must not displace active cards at the server's page limit.
        if !combined.complete && combined.wapps.contains(where: { $0.status == "archived" }) {
            let active = try await listingPage(workspaceId: workspaceId, appNpub: appNpub, archived: false)
            let ids = Set(active.wapps.map(\.id))
            return (active.wapps + combined.wapps.filter { $0.status == "archived" && !ids.contains($0.id) }, false)
        }
        return combined
        #else
        return try await listingPage(workspaceId: workspaceId, appNpub: appNpub, archived: false)
        #endif
    }

    private func listingPage(workspaceId: String, appNpub: String, archived: Bool) async throws -> (wapps: [PersonalWappRecord], complete: Bool) {
        var query = [URLQueryItem(name: "limit", value: String(Self.personalWappLimit))]
        if archived { query.append(URLQueryItem(name: "include_archived", value: "true")) }
        let o = try object(try await client.request(path: try Self.base(workspaceId) + "/personal-wapps",
                                                    query: query, appNpub: appNpub), "personal WApps")
        guard let rows = o["personal_wapps"] as? [[String: Any]] else { throw TowerError.malformed("personal WApps") }
        let wapps = try rows.map { try PersonalWappRecord(raw: rawJSON($0)) }
        guard wapps.allSatisfy({ $0.workspaceId == workspaceId }) else { throw TowerError.malformed("personal WApps") }
        let more = (o["next_cursor"] as? String).map { !$0.isEmpty } ?? false
        return (wapps, rows.count < Self.personalWappLimit && !more)
    }

    // MARK: Personal pins

    /// The viewer's pins through the record-sync priority feed (`family=personal_pin`), read until `has_more` is false.
    /// The feed lists each pin's newest head once; Tower makes the family visible only to its own actor.
    public func personalPins(workspaceId: String, appNpub: String, maxPages: Int = 20) async throws -> (pins: [PinRecord], deleted: [String], ordering: Bool) {
        if let services = client.coreServices {
            try services.require(workspace: workspaceId, app: appNpub)
            guard services.app.boundary.workspaceId == workspaceId, services.app.boundary.appNpub == appNpub else { throw FreshCoreError("native_personal_boundary_mismatch") }
            var pins: [PinRecord] = []
            for row in try await services.app.queryRows(table: "personal_pins") {
                guard let type = row.row["resource_type"]?.text, let id = row.row["resource_id"]?.text else { throw FreshCoreError("invalid_private_pin") }
                let table: String
                switch type { case "thread": table = "threads"; case "task": table = "tasks"; case "document": table = "docs"; case "file": table = "files"; case "channel": table = "channels"; default: throw FreshCoreError("unsupported_pin_source") }
                do {
                    let source = try await services.app.read(table: table, key: id), graph = try await services.app.graph(), directory = try await services.app.authority()
                    let target = try CoreJSON.parse(CoreNativeProjection.row(source, boundary: services.app.boundary, schema: services.app.schema, graph: graph, authority: directory))
                    var fields = row.row.fields!; fields["channel_id"] = type == "channel" ? .string(id) : target["channel_id"] ?? .null; fields["scope_id"] = target["scope_id"] ?? .null
                    pins.append(try PinRecord(raw: CoreJSON.object(fields).canonicalData()))
                } catch let error as FreshCoreError where error.status == 404 { /* A private pin cannot revive an unreadable source. */ }
            }
            return (pins, [], false)
        }
        let base = try Self.base(workspaceId)
        // Capability belongs to the main sync envelope; the priority family feed does not advertise it.
        let capabilities = try object(await client.request(path: base + "/record-sync", query: [URLQueryItem(name: "protocol_version", value: "1"), URLQueryItem(name: "limit", value: "1")], appNpub: appNpub), "record sync capabilities")
        let ordering = capabilities["personal_pin_order_version"] as? Int == 1
        let path = base + "/record-sync/priority"
        var pins: [String: PinRecord] = [:]
        var deleted = Set<String>()
        var cursor: String?
        var restarted = false
        var pages = 0
        while pages < maxPages {
            pages += 1
            var query = [URLQueryItem(name: "family", value: "personal_pin"), URLQueryItem(name: "limit", value: "200")]
            if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
            let data: Data
            do { data = try await client.request(path: path, query: query, appNpub: appNpub) }
            catch TowerError.http(409, "auxiliary_cursor_invalid"?, _) where !restarted {
                // The continuation expired or the record clock moved to a new epoch: start one fresh pass.
                restarted = true; cursor = nil; pins = [:]; deleted = []; continue
            }
            let o = try object(data, "personal pins")
            guard o["protocol_version"] as? Int == 1, let changes = o["changes"] as? [[String: Any]] else { throw TowerError.malformed("personal pins") }
            for change in changes {
                guard change["family"] as? String == "personal_pin", let id = lowerUUID(change["id"] as? String) else { continue }
                if let w = change["workspace_id"] as? String, lowerUUID(w) != workspaceId { throw TowerError.malformed("personal pins") }
                if change["operation"] as? String == "delete" { deleted.insert(id); pins[id] = nil; continue }
                guard let row = change["row"] as? [String: Any] else { continue }
                let pin = try PinRecord(raw: rawJSON(row))
                guard pin.workspaceId == workspaceId, pin.id == id else { throw TowerError.malformed("personal pins") }
                if pins[id].map({ $0.rowVersion < pin.rowVersion }) ?? true { pins[id] = pin }
            }
            guard o["has_more"] as? Bool == true else { return (Array(pins.values), Array(deleted), ordering) }
            guard let next = o["next_cursor"] as? String, !next.isEmpty, next != cursor else { throw TowerError.malformed("personal pins cursor") }
            cursor = next
        }
        throw TowerError.listLimitReached("personal pins")
    }
}
