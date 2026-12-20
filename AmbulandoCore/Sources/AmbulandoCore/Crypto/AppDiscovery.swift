import Foundation

enum AppDiscovery {
    static let type = "ambulando_app_offers_v1"

    static func offers(workspace: String, catalogue: Data, records: [Data]) throws -> [AppDefinitionV1] {
        guard UUID(uuidString: workspace) != nil,
              let schema = try JSONSerialization.jsonObject(with: catalogue) as? [String:Any],
              schema["workspace_id"] as? String == workspace,
              schema["key"] as? String == type,
              schema["access"] as? [String:String] == ["read":"members","write":"admins"],
              let fields = schema["fields"] as? NSArray,
              fields == [["key":"definition","label":"Definition","type":"text","required":true]] as NSArray
        else { throw LibraryFailure.invalid }
        var ids = Set<String>()
        return try records.map { bytes in
            guard let row = try JSONSerialization.jsonObject(with: bytes) as? [String:Any],
                  row["workspace_id"] as? String == workspace, row["type_key"] as? String == type,
                  let values = row["values"] as? [String:String], let json = values["definition"],
                  json.utf16.count <= 10000 else { throw LibraryFailure.invalid }
            let definition = try JSONDecoder().decode(AppDefinitionV1.self, from: Data(json.utf8))
            try PersonalApp(definition: definition, overrides: [:], state: .active, order: 0).validate()
            guard ids.insert(definition.id).inserted else { throw LibraryFailure.invalid }
            return definition
        }
    }

    struct Release: Decodable, Sendable {
        let definition: AppDefinitionV1
        let commit, path, sha256: String
        let platforms: [String]
    }
    private struct Catalogue: Decodable {
        let schema: Int
        let releases: [Release]
    }

    static func releases(_ data: Data, approvedDigest: String, platform: String) throws -> [Release] {
        guard !platform.isEmpty, SHA256Hex.of(data) == approvedDigest,
              String(data: data, encoding: .utf8) != nil else { throw LibraryFailure.invalid }
        let catalogue = try JSONDecoder().decode(Catalogue.self, from: data)
        guard catalogue.schema == 1 else { throw LibraryFailure.invalid }
        var ids = Set<String>()
        for r in catalogue.releases {
            let d = r.definition
            try PersonalApp(definition: d, overrides: [:], state: .active, order: 0).validate()
            guard d.kind == "github", let version = d.version, ids.insert(d.id + "@" + version).inserted,
                  r.commit.wholeMatch(of: /[0-9a-f]{40}/) != nil, r.sha256.wholeMatch(of: /[0-9a-f]{64}/) != nil,
                  r.path.components(separatedBy: "/").allSatisfy({ $0.wholeMatch(of: /[a-zA-Z0-9_-][a-zA-Z0-9_.-]*/) != nil }),
                  r.platforms.allSatisfy({ !$0.isEmpty }) else { throw LibraryFailure.invalid }
        }
        return catalogue.releases.filter { $0.platforms.contains(platform) }
    }
}
