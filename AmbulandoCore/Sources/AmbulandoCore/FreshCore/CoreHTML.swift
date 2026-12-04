import Foundation

enum CoreHTMLManifest {
    static func parse(_ html: String) -> (assets: [CoreJSON], error: String?) {
        let pattern = try! NSRegularExpression(pattern: #"<script\b[^>]*\bid\s*=\s*["']wingman-artifact-assets["'][^>]*>([\s\S]*?)</script\s*>"#, options: [.caseInsensitive])
        let text = html as NSString, matches = pattern.matches(in: html, range: NSRange(location: 0, length: text.length))
        if matches.isEmpty { return ([], nil) }
        guard matches.count == 1 else { return ([], "multiple asset manifests") }
        guard let parsed = try? CoreJSON.parse(Data(text.substring(with: matches[0].range(at: 1)).utf8), limit: 64 * 1024),
              parsed["version"]?.number == 1, let assets = parsed["assets"]?.values, assets.count <= 64 else { return ([], "invalid asset manifest") }
        var names = Set<String>()
        for asset in assets {
            guard let name = asset["name"]?.text, name.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$", options: .regularExpression) != nil, names.insert(name).inserted,
                  let file = asset["file_id"]?.text, (try? CoreValidation.uuid(file)) != nil,
                  let version = asset["version_id"]?.text, (try? CoreValidation.uuid(version)) != nil,
                  let sha = asset["sha256"]?.text, sha.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { return ([], "invalid or duplicate asset entry") }
        }
        return (assets, nil)
    }
}

extension TowerAPI {
    func freshHTMLPayload(_ services: CoreNativeServices, file: String, requested: String?) async throws -> HTMLArtefactPayload {
        let app = services.app, head = try await app.read(table: "files", key: file)
        guard let version = requested ?? head.row["current_version_id"]?.text else { throw FreshCoreError("file_version_unavailable") }
        guard !head.deleted else { throw FreshCoreError("unavailable", status: 404) }
        let saved = try await app.read(table: "file_versions", key: version)
        guard saved.row["file_id"]?.text == file, ["text/html", "application/xhtml+xml"].contains(saved.row["content_type"]?.text ?? ""),
              let size = saved.row["size_bytes"]?.text.flatMap(Int.init), size <= 2 * 1024 * 1024 else { throw FreshCoreError("html_format_unavailable") }
        let bytes = try await CoreFileService(app: app, store: services.store).versionBytes(versionId: version)
        guard let source = String(data: bytes, encoding: .utf8) else { throw FreshCoreError("invalid_html_encoding") }
        let manifest = CoreHTMLManifest.parse(source)
        let nested = try await app.queryRows(table: "file_assets", column: "file_version_id", equals: .string(version))
        guard nested.isEmpty || manifest.assets.isEmpty else { throw FreshCoreError("fresh_html_mixed_asset_namespaces_unsupported") }
        var assets: [[String: Any]] = []
        for entry in nested {
            guard entry.row["file_id"]?.text == file else { throw FreshCoreError("file_asset_binding_mismatch") }
            assets.append(["status": "ready", "name": entry.row["asset_path"]?.text ?? "", "file_id": file, "version_id": version,
                "object_id": entry.row["storage_object_id"]?.text ?? "", "sha256": entry.row["sha256_hex"]?.text ?? "", "content_type": entry.row["content_type"]?.text ?? "", "size_bytes": entry.row["size_bytes"]?.text ?? ""])
        }
        for entry in manifest.assets {
            let name = entry["name"]!.text!, target = entry["file_id"]!.text!, revision = entry["version_id"]!.text!
            do {
                guard !(try await app.read(table: "files", key: target)).deleted else { throw FreshCoreError("unavailable", status: 404) }
                let asset = try await app.read(table: "file_versions", key: revision)
                guard asset.row["file_id"]?.text == target, asset.row["sha256_hex"] == entry["sha256"] else { throw FreshCoreError("file_asset_binding_mismatch") }
                assets.append(["status": "ready", "name": name, "file_id": target, "version_id": revision, "sha256": entry["sha256"]!.text!, "content_type": asset.row["content_type"]?.text ?? "", "size_bytes": asset.row["size_bytes"]?.text ?? ""])
            } catch let error as FreshCoreError where error.status == 404 { assets.append(["status": "unavailable", "name": name]) }
        }
        let html = try await hydratedArtefactHTML(source, content: ["assets": assets], workspaceId: app.boundary.workspaceId, appNpub: app.boundary.appNpub)
        let history = try await app.queryRows(table: "file_versions", column: "file_id", equals: .string(file)), directory = try await app.authority()["members"]?.values ?? []
        let versions = history.map { row in HTMLArtefactVersion(id: row.id, versionNumber: row.row["saved_row_version"]?.text.flatMap(Int.init) ?? 0, createdAt: row.row["created_at"]?.text ?? "",
            createdByActorNpub: directory.first { $0["actor_id"] == row.row["created_by_actor_id"] }?["npub"]?.text, contentType: row.row["content_type"]?.text, sizeBytes: row.row["size_bytes"]?.text.flatMap(Int.init)) }.sorted { $0.versionNumber > $1.versionNumber }
        return .init(fileId: file, versionId: version, versionNumber: saved.row["saved_row_version"]?.text.flatMap(Int.init) ?? 0, currentVersionId: head.row["current_version_id"]?.text,
            currentVersionNumber: versions.first { $0.id == head.row["current_version_id"]?.text }?.versionNumber, digest: saved.row["sha256_hex"]?.text ?? "", html: html, versions: versions, manifestError: manifest.error)
    }
}
