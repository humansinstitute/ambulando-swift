import WebKit
import PrivateHTTP

@main struct CheckNetwork {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let profile = UUID()
        _ = WKWebsiteDataStore(forIdentifier: profile)
        do {
            try await exercise(profile)
        } catch {
            print("FAIL", error)
            try await Task.sleep(for: .seconds(1))
            try await WKWebsiteDataStore.remove(forIdentifier: profile)
            exit(1)
        }
        try await Task.sleep(for: .seconds(1))
        try await WKWebsiteDataStore.remove(forIdentifier: profile)
        print("PASS package, origin isolation, local address denial, HTTPS fetch, revocation")
    }

    @MainActor static func exercise(_ profile: UUID) async throws {
        var zip = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let package = try PrivatePackage(zip)
        zip[zip.count / 2] ^= 1
        precondition((try? PrivatePackage(zip)) == nil)
        let api = package.manifest.origins[0]
        precondition(!package.manifest.permits(api + ".evil.example/"))
        precondition(!package.manifest.permits(api + "@evil.example/"))
        precondition(!package.manifest.permits(api + ":8443/"))
        for address in ["127.0.0.1","169.254.169.254","10.0.0.2","192.168.1.1","172.31.5.4","100.64.0.1"] {
            precondition(site_public(inet_addr(address).bigEndian) == 0)
        }
        let host = try await PrivateSiteViewer(package: package, profile: profile, configure: { _ in })
        let web = host.web
        host.valid = { true }
        host.start()
        for _ in 0..<100 {
            if (try? await web.evaluateJavaScript("document.readyState === 'complete' && !!document.title")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let title = web.title, !title.isEmpty else { throw CocoaError(.fileReadUnknown) }
        print("Loaded", title)
        let result = try await web.callAsyncJavaScript("""
          if (!indexedDB || !CompressionStream || !DecompressionStream) return 'missing storage or gzip';
          const native = window.webkit.messageHandlers.privateFetch;
          for (const headers of [{cookie:'a=b'},{host:'evil.invalid'},{authorization:'a\\r\\nb'}]) {
            try { await native.postMessage({url:api,method:'GET',headers,data:''}); return 'header accepted' } catch {}
          }
          for (const url of ['https://example.invalid/',api+'.evil.invalid/',api+'@evil.invalid/']) {
            try { await fetch(url); return 'unexpected success' } catch {}
          }
          const response = await fetch(api+'/.well-known/nstack.json',{credentials:'omit',redirect:'error'});
          return [response.status, (await response.text()).length];
          """, arguments: ["api":api], contentWorld: .page)
        guard let response = result as? [Int], response.first == 200, response.last! > 0 else { throw CocoaError(.fileReadUnknown) }
        host.network.revoke()
        let denied = try await web.callAsyncJavaScript("try { await fetch(api); return false } catch { return true }", arguments: ["api":api], contentWorld: .page)
        precondition(denied as? Bool == true)
    }
}
