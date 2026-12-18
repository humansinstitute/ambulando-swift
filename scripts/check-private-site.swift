// Compile with -D PRIVATE_SITE_CHECK and AmbulandoMac/PrivateSiteViewer.swift and pass the authorized release archive path.
import WebKit

@main struct CheckPrivateSite {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let zip = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        var bad = zip
        bad[41] ^= 1
        precondition((try? MusterRelease.page(bad)) == nil)
        let first = UUID(), second = UUID()
        do {
            try await check(zip, first, second)
        } catch {
            print("FAIL", error)
            try await clean(first, second)
            exit(1)
        }
        try await clean(first, second)
        print("PASS verified release, tamper rejection, photo save/reopen, account isolation, encrypted export/restore, blocked fetch and navigation")
    }

    @MainActor static func clean(_ first: UUID, _ second: UUID) async throws {
        for id in [first, second] {
            for attempt in 0...10 {
                do { try await WKWebsiteDataStore.remove(forIdentifier: id); break }
                catch {
                    if attempt == 10 { throw error }
                    try await Task.sleep(for: .milliseconds(250))
                }
            }
        }
    }

    @MainActor static func check(_ zip: Data, _ first: UUID, _ second: UUID) async throws {
        let backup = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: backup) }
        for pass in 0...2 {
            let host = try await PrivateSiteViewer(zip: zip, profile: pass == 2 ? second : first)
            let web = host.web
            defer { withExtendedLifetime(host) {} }
            func wait(_ test: String) async throws {
                for _ in 0..<100 {
                    if (try? await web.evaluateJavaScript(test)) as? Bool == true { return }
                    try await Task.sleep(for: .milliseconds(100))
                }
                print("Timed out", test, web.url as Any, try await web.evaluateJavaScript("[document.getElementById('photoStatus')?.textContent,document.getElementById('editor')?.open,document.body.textContent.slice(0,700)]") as Any)
                throw CocoaError(.fileReadUnknown)
            }
            try await wait("!!document.getElementById('add') && document.readyState==='complete'")
            try await wait("typeof window.nostr==='undefined' && !window.webkit?.messageHandlers?.signEvent")
            if pass == 0 {
                _ = try await web.evaluateJavaScript("""
                    document.getElementById('add').click();
                    document.getElementById('unit').value='Test miniature';
                    document.getElementById('notes').value='Blue armour';
                    const canvas=document.createElement('canvas'); canvas.width=40; canvas.height=40;
                    canvas.toBlob(blob=>{
                      const d=new DataTransfer(); d.items.add(new File([blob],'sample.png',{type:'image/png'}));
                      const input=document.getElementById('file'); input.files=d.files; input.dispatchEvent(new Event('change'));
                    }); void 0
                    """)
                try await wait("document.getElementById('photoStatus').textContent.includes('metadata removed')")
                _ = try await web.evaluateJavaScript("document.getElementById('save').click()")
            }
            let found = "document.body.textContent.includes('Test miniature') && document.body.textContent.includes('Blue armour') && !!document.querySelector('#grid img[src^=\"data:image/jpeg\"]')"
            if pass < 2 { try await wait(found) }
            else {
                try await Task.sleep(for: .milliseconds(500))
                try await wait("!document.body.textContent.includes('Test miniature')")
            }
            if pass != 0 {
                host.testDestination = backup
                _ = try await web.evaluateJavaScript("""
                    document.getElementById('storage').click();
                    document.getElementById('backup').open=true;
                    document.getElementById('pass').value='Synthetic fixture passphrase';
                    """)
                if pass == 1 {
                    try await wait("!!document.getElementById('part').selectedOptions.length")
                    _ = try await web.evaluateJavaScript("document.getElementById('exporter').click()")
                    for _ in 0..<100 {
                        if let bytes = try? Data(contentsOf: backup), !bytes.isEmpty { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                } else {
                    let data = try Data(contentsOf: backup)
                    guard !String(decoding: data, as: UTF8.self).contains("Test miniature") else { throw CocoaError(.fileReadCorruptFile) }
                    _ = try await web.evaluateJavaScript("""
                        const transfer=new DataTransfer();
                        transfer.items.add(new File([atob('\(data.base64EncodedString())')],'test.json',{type:'application/json'}));
                        const input=document.getElementById('importer');
                        input.files=transfer.files; input.dispatchEvent(new Event('change'));
                        """)
                    try await wait(found)
                }
            }
            _ = try await web.evaluateJavaScript("""
                window.blocked=false;
                document.addEventListener('securitypolicyviolation', e=>{if(e.effectiveDirective==='connect-src')window.blocked=true});
                fetch('https://muster.invalid/probe').catch(()=>{}); void 0
                """)
            try await wait("window.blocked")
            _ = try await web.evaluateJavaScript("location.href='about:blank'; void 0")
            try await Task.sleep(for: .milliseconds(250))
            try await wait("!!document.getElementById('add')")
        }
    }
}
