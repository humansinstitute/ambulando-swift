import Foundation

public struct WorkspaceAppOffers: Sendable {
    public struct Row: Identifiable, Sendable, Equatable {
        public let id: String
        public let revision: Int
        public let app: PersonalApp
    }
    public let rows: [Row]
    public let canCurate: Bool
    let installed: Bool
    public enum Change: Sendable {
        case publish(AppDefinitionV1)
        case update(Row,AppDefinitionV1)
        case withdraw(Row)
    }
}

extension WorkspaceSync {
    public func appOffers(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord,
                          change: WorkspaceAppOffers.Change? = nil) async throws -> WorkspaceAppOffers {
        let scope = connection.id + "/" + workspace.id + "/" + workspace.appNpub
        return try await engine.perform("app-offers:" + scope, priority:.user) {
            try await identity.requireSigner(npub:connection.signerNpub)
            guard !workspace.hasPrivateSync else { throw LibraryFailure.invalid }
            let client = api(origin:try TowerOrigin(connection.origin)).client
            let root = try TowerAPI.base(workspace.id) + "/org-data"
            let records = root + "/types/" + AppDiscovery.type + "/records"
            let current = try await Self.loadOffers(client,connection,workspace,root,records)
            guard let change else { return current }
            guard current.canCurate, try await client.encryptedScope(workspaceId:workspace.id,appNpub:workspace.appNpub) == nil
            else { throw LibraryFailure.invalid }
            func write(_ method: String, _ path: String, _ bytes: Data) async throws {
                try await identity.requireSigner(npub:connection.signerNpub)
                try Task.checkCancellation()
                _ = try await client.request(method:method,path:path,appNpub:workspace.appNpub,jsonBody:bytes)
            }
            func body(_ definition: AppDefinitionV1, revision: Int? = nil) throws -> Data {
                try PersonalApp(definition:definition,overrides:[:],state:.active,order:0).validate()
                let json = String(decoding:try JSONEncoder().encode(definition),as:UTF8.self)
                guard json.utf16.count <= 10000 else { throw LibraryFailure.full }
                var payload: [String:Any] = ["values":["definition":json]]
                if let revision { payload["expected_revision"] = revision }
                return try JSONSerialization.data(withJSONObject:payload)
            }
            switch change {
            case .publish(let definition):
                guard !current.rows.contains(where:{ $0.app.id == definition.id }) else { throw LibraryFailure.invalid }
                let data = try body(definition)
                if !current.installed {
                    let schema = #"{"key":"ambulando_app_offers_v1","label":"App offers","access":{"read":"members","write":"admins"},"fields":[{"key":"definition","label":"Definition","type":"text","required":true}]}"#
                    try await write("POST",root + "/types",Data(schema.utf8))
                    let created = try await Self.loadOffers(client,connection,workspace,root,records)
                    guard created.installed, created.canCurate, created.rows.isEmpty else { throw LibraryFailure.invalid }
                }
                try await write("POST",records,data)
            case .update(let row,let definition):
                guard current.rows.contains(row), definition.id == row.app.id else { throw LibraryFailure.invalid }
                try await write("PATCH",records + "/" + row.id,body(definition,revision:row.revision))
            case .withdraw(let row):
                guard current.rows.contains(row) else { throw LibraryFailure.invalid }
                try await write("DELETE",records + "/" + row.id,JSONEncoder().encode(["expected_revision":row.revision]))
            }
            return try await Self.loadOffers(client,connection,workspace,root,records)
        }
    }

    private static func loadOffers(_ client: TowerClient,_ connection: ConnectionRecord,_ workspace: WorkspaceRecord,
                                   _ root: String,_ records: String) async throws -> WorkspaceAppOffers {
        func verified(_ data: Data) throws -> [String:Any] {
            guard let obj = try JSONSerialization.jsonObject(with:data) as? [String:Any],
                  obj["workspace_id"] as? String == workspace.id,
                  let identity = obj["identity"] as? [String:Any],
                  identity["workspace_id"] as? String == workspace.id,
                  identity["app_npub"] as? String == workspace.appNpub,
                  let tower = identity["tower_service_npub"] as? String, NostrKeys.isValidNpub(tower),
                  connection.towerNpub == nil || connection.towerNpub == tower,
                  let owner = identity["workspace_owner_npub"] as? String,NostrKeys.isValidNpub(owner),
                  workspace.ownerNpub == nil || workspace.ownerNpub == owner else { throw LibraryFailure.invalid }
            return obj
        }
        let catalogue = try verified(await client.request(path:root + "/catalogue",appNpub:workspace.appNpub))
        guard let caps = catalogue["capabilities"] as? [String:Bool], caps["read"] == true,
              let types = catalogue["types"] as? [[String:Any]] else { throw LibraryFailure.invalid }
        let admin = caps["schema"] == true && caps["write"] == true
        let matches = types.filter { $0["key"] as? String == AppDiscovery.type }
        guard let type = matches.first else { return .init(rows:[],canCurate:admin,installed:false) }
        guard matches.count == 1, let access = type["capabilities"] as? [String:Bool], access["read"] == true
        else { throw LibraryFailure.invalid }
        let schema = try JSONSerialization.data(withJSONObject:type)
        _ = try AppDiscovery.offers(workspace:workspace.id,catalogue:schema,records:[])
        var cursor = "", rows = [[String:Any]]()
        while true {
            let query = cursor.isEmpty ? [] : [URLQueryItem(name:"cursor",value:cursor)]
            let page = try verified(await client.request(path:records,query:query,appNpub:workspace.appNpub))
            guard let items = page["records"] as? [[String:Any]], let more = page["has_more"] as? Bool,
                  rows.count + items.count <= 10000 else { throw LibraryFailure.invalid }
            rows += items
            if !more { break }
            guard let next = page["next_cursor"] as? String, next > cursor,
                  UUID(uuidString:next) != nil, items.last?["id"] as? String == next else { throw LibraryFailure.invalid }
            cursor = next
        }
        let definitions = try AppDiscovery.offers(workspace:workspace.id,catalogue:schema,
            records:rows.map { try JSONSerialization.data(withJSONObject:$0) })
        let offers = try zip(rows,definitions).map { row,d in
            guard let id = row["id"] as? String, UUID(uuidString:id) != nil, let revision = row["revision"] as? Int,
                  revision > 0 else { throw LibraryFailure.invalid }
            return WorkspaceAppOffers.Row(id:id,revision:revision,app:PersonalApp(definition:d,overrides:[:],state:.active,order:0))
        }
        return .init(rows:offers,canCurate:admin && access["schema"] == true && access["write"] == true,installed:true)
    }
}
