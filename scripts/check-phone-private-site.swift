// Run with a synthetic Tracker v1 ZIP. No live signer, workspace or network.
import WebKit

@main struct CheckPhonePrivateSite {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let profile = UUID()
        do {
            try await exercise(profile)
        } catch {
            try await Task.sleep(for: .seconds(1))
            try? await WKWebsiteDataStore.remove(forIdentifier: profile)
            throw error
        }
        try await Task.sleep(for: .seconds(1))
        try await WKWebsiteDataStore.remove(forIdentifier: profile)
        print("PASS Tracker package, scoped methods, WebKit sign-in, denied session and private rows query")
    }

    @MainActor static func exercise(_ profile: UUID) async throws {
        typealias Policy = PrivateRowsPolicy
        var data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let package = try PrivatePackage(data)
        data[data.count / 2] ^= 1
        precondition((try? PrivatePackage(data)) == nil)
        precondition(package.iconPNG != nil)
        func approved(_ workspace: String, _ app: String) -> String? {
            Policy.approvedApp(package.manifest, origin: Policy.server, workspaceID: workspace, app: app,
                               fileID: "", channel: "", revision: 0, digest: package.digest)
        }
        precondition(approved(Policy.workspace, Policy.routing) == Policy.dataApp)
        precondition(approved(UUID().uuidString, Policy.routing) == nil)
        precondition(approved(Policy.workspace, Policy.dataApp) == nil)
        let path = Policy.namespace + "/rows-v1/records/query"
        precondition(Policy.allows(path, method: "POST", approvedApp: Policy.dataApp))
        precondition(!Policy.allows(path, method: "GET", approvedApp: Policy.dataApp))
        for bad in [path + "?x", path + "/../query", path.replacingOccurrences(of: Policy.dataApp, with: Policy.routing),
                    path.replacingOccurrences(of: Policy.server, with: Policy.server + ".invalid")] {
            precondition(!Policy.allows(bad, method: "POST", approvedApp: Policy.dataApp))
        }
        let host = try await PrivateSiteViewer(package: package, profile: profile, configure: { _ in })
        defer { host.revoke(); host.web.stopLoading() }
        // Native fetch remains revoked throughout. The mock checks the package's real request sequence.
        host.start()
        for _ in 0..<100 {
            if (try? await host.web.evaluateJavaScript("!!document.querySelector('#open')")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let result = try await host.web.callAsyncJavaScript("""
            const button = document.querySelector('#open');
            const pub = '11'.repeat(32);
            const owner = 'npub1zyg3zyg3zyg3zyg3zyg3zyg3zyg3zyg3zyg3zyg3zyg3zyg3zygse4sl3h';
            window.nostr = {getPublicKey:()=>pub, signEvent:e=>({...e,pubkey:pub}),nip44:{encrypt(){},decrypt(){}}};
            const identity = {workspace_id:workspace, app_npub:routing};
            const seen = [];
            window.fetch = async (url, init) => {
                const action = url.split('/').pop();
                const event = JSON.parse(atob(init.headers.Authorization.slice(6)));
                if (init.headers['x-flightdeck-pg-app-npub'] !== routing || event.tags[0][1] !== url ||
                    event.tags[1][1] !== init.method || event.kind !== 27235) throw Error("scope");
                seen.push(action);
                if (seen.length === 1) return new Response('{}',{status:403});
                const responses = {
                    me:{identity,actor:{npub:owner},permissions:[]},
                    registration:{identity,registration:{app_npub:app,installed:true,enabled:true,app_name:'Tracker',capabilities:['app_rows.private_only']}},
                    status:{version:1,available:true,append_only:false},
                    query:{version:1,rows:[],has_more:false,next_after:null}
                };
                return new Response(JSON.stringify(responses[action]));
            };
            button.click();
            const wait = () => new Promise(r=>setTimeout(r,50));
            for(let i=0;i<60 && (!seen.length || button.disabled);i++) await wait();
            if(button.hidden || seen.join()!=='me') return 'unexpected access';
            button.click();
            for(let i=0;i<100 && (!button.hidden || !seen.includes('query'));i++) await wait();
            return seen.join() + ':' + button.hidden + ':' + document.querySelector('#error').textContent;
            """, arguments: ["workspace":Policy.workspace, "routing":Policy.routing, "app":Policy.dataApp], contentWorld: .page)
        guard let text = result as? String, text.hasPrefix("me,me,registration,status,query:true:") else {
            print("Unexpected synthetic sequence", result ?? "nil")
            throw CocoaError(.fileReadUnknown)
        }
        var closed = false
        host.closeForReload = { closed = true }
        _ = try? await host.web.evaluateJavaScript("document.querySelector('#lock').click()")
        for _ in 0..<50 where !closed { try await Task.sleep(for: .milliseconds(50)) }
        guard closed, host.web.isHidden, host.network.viewer == nil else { throw CocoaError(.fileReadUnknown) }
        print("PASS Tracker Lock hides and revokes the document")
    }
}
