import Foundation

/// Catalogue bytes and pin ship together in a reviewed client build. Offers cannot override either.
public enum AppMarketplace {
    static let catalogue = Data("{\"schema\":1,\"releases\":[]}\n".utf8)
    static let pin = "4d40c29976b0ea0e488ae9c002aaf22f867f31e9d6b9a3e8e535979d7300df4c"
    #if os(macOS)
    static let platform = "mac"
    #else
    static let platform = "iphone"
    #endif

    public struct Release: Sendable, Identifiable {
        let record: AppDiscovery.Release
        public var id: String { record.definition.id + "@" + (record.definition.version ?? "") }
        public var definition: AppDefinitionV1 { record.definition }
        public var commit: String { record.commit }
        public var digest: String { record.sha256 }
        public var path: String { record.path }
        public var app: PersonalApp { PersonalApp(definition:definition,overrides:[:],state:.active,order:0) }
    }

    public static func releases() throws -> [Release] {
        try AppDiscovery.releases(catalogue,approvedDigest:pin,platform:platform).map { Release(record:$0) }
    }

    static func approved(_ definition: AppDefinitionV1) throws -> Release {
        guard let release = try releases().first(where:{ $0.definition == definition }),
              release.path.hasSuffix(".html"), definition.permissions.isEmpty else { throw LibraryFailure.invalid }
        return release
    }

    private static func file(_ release: Release) -> URL {
        URL.applicationSupportDirectory.appendingPathComponent("AppReleases",isDirectory:true).appendingPathComponent(release.digest)
    }

    /// Render as native text. No WebKit, HTML importer, navigation, network or script environment.
    static func document(_ bytes: Data, digest: String) throws -> String {
        guard bytes.count <= 524288, SHA256Hex.of(bytes) == digest,
              let html = String(data:bytes,encoding:.utf8), !html.utf8.contains(0),
              html.lowercased().hasPrefix("<!doctype html>") else { throw LibraryFailure.invalid }
        let body = html.dropFirst(15).trimmingCharacters(in:.whitespacesAndNewlines)
        guard body.lowercased().hasPrefix("<html>"),body.lowercased().hasSuffix("</html>") else { throw LibraryFailure.invalid }
        let allowed: Set<String> = ["html","head","title","body","main","section","article","p","h1","h2","h3","h4","h5","h6","strong","em","ul","ol","li","div","span","pre","code","br","hr"]
        var stack = [String](), output = ""
        for token in body.components(separatedBy:"<").dropFirst() {
            guard let end = token.firstIndex(of:">") else { throw LibraryFailure.invalid }
            let tag = token[..<end].lowercased()
            let closing = tag.hasPrefix("/")
            let name = closing ? String(tag.dropFirst()) : tag
            guard allowed.contains(name) else { throw LibraryFailure.invalid }
            if closing {
                guard stack.popLast() == name else { throw LibraryFailure.invalid }
            } else if name != "br" && name != "hr" { stack.append(name) }
            if !["span","strong","em","code"].contains(name) { output += "\n" }
            output += token[token.index(after:end)...]
        }
        guard stack.isEmpty else { throw LibraryFailure.invalid }
        return output
    }

    public static func read(_ definition: AppDefinitionV1) async throws -> String {
        let release = try approved(definition)
        return try document(Data(contentsOf:file(release)),digest:release.digest)
    }

    static func download(_ definition: AppDefinitionV1) async throws {
        let release = try approved(definition)
        let repo = definition.ref.split(separator:"/").prefix(2).joined(separator:"/")
        guard let url = URL(string:"https://raw.githubusercontent.com/" + repo + "/" + release.commit + "/" + release.path)
        else { throw LibraryFailure.invalid }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration:config,delegate:ReleaseRedirectBlocker(),delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        let (stream,response) = try await session.bytes(from:url)
        guard response.url == url,(response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength <= 524288 else { throw LibraryFailure.invalid }
        var bytes = Data()
        for try await byte in stream {
            guard bytes.count < 524288 else { throw LibraryFailure.full }
            bytes.append(byte)
        }
        _ = try document(bytes,digest:release.digest)
        try Task.checkCancellation()
        let target = file(release)
        try FileManager.default.createDirectory(at:target.deletingLastPathComponent(),withIntermediateDirectories:true)
        try bytes.write(to:target,options:.atomic)
    }
}

private final class ReleaseRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension WorkspaceSync {
    public func installApprovedApp(_ selected: AppMarketplace.Release) async throws {
        try await engine.perform("marketplace:" + selected.digest,priority:.user) {
            try await AppMarketplace.download(selected.definition)
        }
    }
}
