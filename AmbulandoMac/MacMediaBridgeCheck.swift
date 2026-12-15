#if DEBUG
import AppKit
import AmbulandoCore
import SwiftUI
import WebKit

extension MacThreadRegression {
    /// Real host integration for the File and media bridge: the production runtime view, WKWebView sandbox, gesture
    /// monitor, Sync, store and host player, driving an unmodified bundle against signed synthetic NStack routes.
    /// Arguments: -AmbulandoRuntimeScenario <writable json> -AmbulandoMediaBundle <html> -AmbulandoMediaSample <mp4>.
    static func mediaBridgeCheck(model: AppModel) async throws {
        try require(Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test" && NappletRuntimeFixture.enabled, "isolated post-build Test scenario")
        guard let w = model.selectedWorkspace, let c = model.connection, let sync = model.sync, let store = model.store, let fixture = model.fixture else { throw Failure(description: "fixture context") }
        func argument(_ name: String) throws -> URL {
            let args = ProcessInfo.processInfo.arguments
            guard let at = args.firstIndex(of: name), args.indices.contains(at + 1) else { throw Failure(description: "missing \(name)") }
            return URL(fileURLWithPath: args[at + 1])
        }
        let html = String(decoding: try Data(contentsOf: argument("-AmbulandoMediaBundle")), as: UTF8.self)
        let movie = try Data(contentsOf: argument("-AmbulandoMediaSample"))
        try require(w.id == FixtureTower.studio, "studio workspace selected")
        let manifest = try NappletRuntimeManifest.parse(html: html)
        try require(manifest.unsupportedReason == nil, "bundle supported by host runtime 4")
        let id = manifest.id, channel = FixtureTower.generalChannel
        let uuid = { UUID().uuidString.lowercased() }
        let project = uuid(), projectVersion = uuid(), video = uuid(), submitted = uuid(), latest = uuid(), denied = uuid()
        let stamp = "2026-12-15T00:00:00.000Z"
        func version(_ id: String, _ n: Int, _ type: String, _ bytes: Data) -> [String: Any] {
            ["id": id, "version_number": n, "content_type": type, "size_bytes": bytes.count, "sha256_hex": SHA256Hex.of(bytes), "created_at": stamp, "base64": bytes.base64EncodedString()]
        }
        func row(_ id: String, _ name: String, _ type: String, head: String) -> [String: Any] {
            ["id": id, "workspace_id": w.id, "channel_id": channel, "display_name": name, "content_type": type, "current_version_id": head,
             "record_state": "active", "row_version": 1, "created_at": stamp, "updated_at": stamp]
        }
        let document = try JSONSerialization.data(withJSONObject: ["schema": "ambulando.screening.v1", "workspace_id": w.id, "channel_id": channel,
            "title": "Bridge check", "description": "Real host integration", "videos": [["file_id": video, "version_id": submitted, "title": "Opening", "note": "Pacing?"]]])
        var scenario = try fixture.tower.runtimeNapplet.scenario()
        scenario["apps"] = [["id": id, "file": uuid(), "version": uuid(), "html": html, "collection": "feedback", "collectionID": uuid()]]
        scenario["files"] = [
            project: ["row": row(project, "Bridge check.screening.json", "application/json", head: projectVersion), "versions": [version(projectVersion, 1, "application/json", document)]],
            video: ["row": row(video, "Opening.mp4", "video/mp4", head: latest), "versions": [version(submitted, 1, "video/mp4", movie), version(latest, 2, "video/mp4", movie)]],
            denied: ["row": row(denied, "Hidden plans.screening.json", "application/json", head: uuid()), "versions": [], "status": 403],
        ]
        try fixture.tower.runtimeNapplet.write(scenario)
        // Local synced index: the project and a File NStack now denies. Fresh list state avoids a background refresh.
        let local = try [project, denied].map { try FileRecord(raw: JSONSerialization.data(withJSONObject: (scenario["files"] as! [String: [String: Any]])[$0]!["row"]!)) }
        _ = try await store.writer.upsertFiles(workspaceId: w.id, local)
        // Ordinary File sync now lists the scenario Files; wait for the local index to hold the project.
        await sync.refreshFiles(c, w, channelId: channel, priority: .user, force: true)
        for _ in 0..<200 {
            if (try? await store.reader.screeningFiles(workspaceId: w.id))?.contains(where: { $0.id == project }) == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await sync.refreshRuntimeApps(c, w)
        let context = try sync.runtimeContext(c, w)
        try NappletRuntimeTrust().forget(context: context, publisher: model.connection!.signerNpub, napplet: id)

        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 900, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.orderOut(nil) }
        window.contentView = NSHostingView(rootView: NappletRuntimeView(workspace: w, id: id).environment(model).environment(\.scenePhase, .active).frame(width: 900, height: 760))
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); await settle()
        for _ in 0..<200 { if find(window, "runtime.approve") != nil { break }; try await Task.sleep(for: .milliseconds(30)) }
        try require(containsText(window, "Find JSON Files named *.screening.json"), "approval explains the Files declaration")
        try press(window, "runtime.approve")
        func web(_ view: NSView?) -> WKWebView? {
            if let view = view as? WKWebView { return view }
            for child in view?.subviews ?? [] { if let found = web(child) { return found } }; return nil
        }
        var page: NappletPage?, view: WKWebView?
        for _ in 0..<300 {
            if let v = web(window.contentView), let p = v.navigationDelegate as? NappletPage, p.bundleFrame != nil { page = p; view = v; break }
            try await Task.sleep(for: .milliseconds(30))
        }
        guard let page, let view, let frame = page.bundleFrame else { throw Failure(description: "bundle frame mounted") }
        let mounted = Date()
        func js(_ source: String) async throws -> Any? {
            do { return try await view.callAsyncJavaScript(source, in: frame, contentWorld: .page) }
            catch {
                print("MEDIA_DEBUG js failed at \(Int(Date().timeIntervalSince(mounted)))s samePage=\(web(window.contentView) === view) source=\(source.prefix(60))")
                throw error
            }
        }
        func text() async -> String { (try? await js("return document.body.innerText")) as? String ?? "" }
        func wait(_ label: String, _ attempts: Int = 300, _ ok: () async -> Bool) async throws {
            for _ in 0..<attempts { if await ok() { return }; try await Task.sleep(for: .milliseconds(50)) }
            print("MEDIA_DEBUG text=\(await text())"); throw Failure(description: label)
        }
        _ = try await js("""
            window.__events=[];window.__results=[];
            addEventListener('message',e=>{const d=e.data;if(d?.type==='wingman-napplet-event')__events.push(d);if(d?.type==='wingman-napplet-result')__results.push(d);});return true
            """)
        do { try await wait("project discovered") { await text().contains("Bridge check") } }
        catch {
            let rows = (try? await store.reader.screeningFiles(workspaceId: w.id))?.map { $0.displayName + "@" + $0.channelId } ?? []
            let channels = (try? await store.reader.channels(workspaceId: w.id))?.map(\.id) ?? []
            print("MEDIA_DEBUG local=\(rows) generalLocal=\(channels.contains(channel))")
            let probe = NappletBridgeSession(binding: .init(context: context, installation: id, digest: String(repeating: "0", count: 64), session: "probe"))
            let request = try NappletRuntimeRequest.parse(JSONSerialization.data(withJSONObject: ["type": "wingman-napplet-data", "version": 3, "session": String(repeating: "a", count: 32), "requestId": "p", "operation": "discover", "capability": "channel_files", "limit": 20, "cursor": NSNull(), "channel_id": NSNull()]), session: String(repeating: "a", count: 32), manifest: manifest)
            do { print("MEDIA_DEBUG direct=" + String(decoding: try await sync.bridgeDiscover(c, w, manifest: manifest, request: request, session: probe), as: UTF8.self)) }
            catch { print("MEDIA_DEBUG directError=\(error)") }
            throw error
        }
        try require(!(await text()).contains("Hidden plans"), "denied File title never reaches the frame")
        _ = try await js("document.querySelector('[data-project]').click();return true")
        try await wait("cuts resolved") { let t = await text(); return t.contains("Submitted · V1") && t.contains("Latest · V2") }
        let handle = try await js("""
            const r=__results.map(x=>x.result).find(x=>x&&x.items);return r.items[0].revisions.find(v=>v.pinned).handle
            """) as? String ?? ""
        try require(NappletRuntimeRequest.token(handle), "resolve returned a handle for the pinned cut")
        // A scripted present without a host-observed gesture is refused.
        _ = try await js("parent.postMessage({type:'wingman-napplet-data',version:3,session:window.nappletSession,requestId:'scripted1',operation:'present',capability:'file_media',handle:\(NappletPage.json(handle))},'*');return true")
        try await wait("scripted present refused") { ((try? await js("return __results.some(r=>r.requestId==='scripted1'&&r.status==='error'&&r.code==='gesture_required')")) as? Bool) == true }
        try require(window.attachedSheet == nil, "no player without a gesture")
        func click(_ selector: String) async throws {
            guard let rect = try await js("const r=document.querySelector(\(NappletPage.json(selector))).getBoundingClientRect();return [r.x+r.width/2,r.y+r.height/2]") as? [Double] else { throw Failure(description: "locate \(selector)") }
            // A shell-launched app is inactive and cannot take key status, so WebKit would drop the click. The native
            // event still goes through NSApp.sendEvent, where the host gesture monitor observes it, then the frame
            // receives the button activation. A script alone (above) is refused without that observed gesture.
            let point = view.convert(NSPoint(x: rect[0], y: rect[1]), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { continue }
                NSApp.sendEvent(event)
            }
            _ = try await js("document.querySelector(\(NappletPage.json(selector))).click();return true")
        }
        func player() -> NSWindow? { window.attachedSheet ?? NSApp.windows.first { $0 !== window && $0.isVisible && find($0, "runtime.player") != nil } }
        try await click("[data-play]")
        do { try await wait("host player presented") { player() != nil } }
        catch {
            print("MEDIA_DEBUG results=\(String(describing: try? await js("return JSON.stringify(__results.slice(-3).map(r=>({id:r.requestId,s:r.status,c:r.code,k:r.result&&Object.keys(r.result)})))")))")
            print("MEDIA_DEBUG windows=\(NSApp.windows.map { "\($0.title)|\($0.isVisible)|\($0 === window)" }) sheet=\(String(describing: window.attachedSheet)) key=\(window.isKeyWindow)")
            throw error
        }
        try await wait("original verified and loaded", 400) { player().map { !containsText($0, "Checking access") } ?? false }
        try require(player().map { !containsText($0, "unavailable") && !containsText($0, "cannot be played") } ?? false, "verified original playing")
        try press(player()!, "runtime.player.close")
        try await wait("closed event reported") { ((try? await js("return __events.some(e=>e.state==='closed')")) as? Bool) == true }
        // Notes persist in the napplet's own collection.
        _ = try await js("const t=document.querySelector('textarea');t.value='Tighten the first shot';t.dispatchEvent(new Event('input',{bubbles:true}));[...document.querySelectorAll('button')].find(b=>b.textContent==='Save notes').click();return true")
        try await wait("feedback saved") {
            let apps = ((try? fixture.tower.runtimeNapplet.scenario())?["apps"] as? [[String: Any]]) ?? []
            return ((apps.first?["history"] as? [[String: Any]])?.last?["data"] as? [String: Any])?["note"] as? String == "Tighten the first shot"
        }
        // Media access loss during playback stops the player with a revoked outcome.
        try await click("[data-play]")
        try await wait("player reopened") { player() != nil }
        try await wait("second load", 400) { player().map { !containsText($0, "Checking access") } ?? false }
        try fixture.tower.runtimeNapplet.setFileStatus(video, 403)
        try await wait("playback revoked after access loss", 700) { ((try? await js("return __events.some(e=>e.state==='revoked')")) as? Bool) == true }
        try require(player().map { containsText($0, "access to this video changed") } ?? false, "player explains the stop")
        if let shot = ProcessInfo.processInfo.environment["AMBULANDO_MEDIA_SHOT"], let image = try? await view.takeSnapshot(configuration: nil),
           let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: shot))
        }
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        window.contentView = NSHostingView(rootView: Text("Context closed"))
        await settle()
        print("MEDIA_BRIDGE_PASS discover deniedTitleHidden read resolve submittedLatest scriptedPresentRefused gesturePresent verifiedPlayback closedEvent feedbackSaved revokedOnAccessLoss")
    }
}
#endif
