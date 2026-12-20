#if DEBUG
import AppKit
import AmbulandoCore
import SwiftUI
import WebKit

extension MacThreadRegression {
    /// Production Mac Apps UI, backed by the isolated SQLite partition and offline fixture transport.
    static func appsHubCheck(_ main: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test",
              let fixture = model.fixture, let workspace = model.selectedWorkspace,
              let connection = model.connection, let store = model.store else { throw Failure(description: "Apps hub fixture") }
        fixture.offline = true
        defer { fixture.offline = false }
        let app = try PersonalWappRecord(raw: JSONSerialization.data(withJSONObject: [
            "id": "00000000-0000-4000-8000-000000000201", "workspace_id": workspace.id,
            "title": "Cached app with a longer useful name", "description": "A real cached personal WApp launcher.",
            "launch_url": "https://apps.example.invalid/cached", "sort_order": 0, "status": "active", "row_version": 1]))
        try await store.writer.replacePersonalWapps(connectionId: connection.id, workspaceId: workspace.id, [app])
        let foreign = try PersonalWappRecord(raw: JSONSerialization.data(withJSONObject: [
            "id": app.id, "workspace_id": workspace.id, "title": "Other account app", "launch_url": "https://other.invalid", "status": "active", "row_version": 1]))
        let other = try await store.writer.saveConnection(ConnectionRecord(origin: try TowerOrigin("https://other-account.example.invalid"), signerNpub: connection.signerNpub, towerNpub: nil))
        try await store.writer.replacePersonalWapps(connectionId: other.id, workspaceId: workspace.id, [foreign])
        let agentData = try JSONSerialization.data(withJSONObject: [["npub": connection.signerNpub, "address": "https://apps.example.invalid/agent"]])
        try await store.writer.setState(WorkspaceSync.personalAgentsKey(connection.id, workspace.id), String(decoding: agentData, as: UTF8.self))
        guard let scope = model.siteScope, let identity = model.sync?.identity else { throw Failure(description: "site scope") }
        let key = "SiteListings." + scope
        let prior = UserDefaults.standard.data(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.set(prior, forKey: key) }
        print("APPS_FIXTURE_DIRECTORY \(fixture.directory.path)")
        model.publicSites.store = PublicSiteStore(root: fixture.directory.appendingPathComponent("test-public"))
        let html = Data("<title>Inventory</title>".utf8)
        let event = try await identity.sign(.init(kind: 35128, tags: [
            ["d", "inventory"], ["path", "/index.html", SHA256Hex.of(html)]
        ], content: ""))
        let pin = try PublicNSite(event: event, scope: scope)
        try await model.publicSites.store.install(pin, fetch: { _ in html })
        model.publicSites.revision += 1
        let manual = MacSiteListing(scope: scope)
        try model.updateSiteRow(manual, .edit(.init(name: "Manual agent", destination: "https://apps.example.invalid/agent")))
        guard let sync = model.sync else { throw Failure(description:"Missing sync") }
        let library = try PersonalAppStore(connection:connection,sync:sync,root:fixture.directory)
        let saved = try await library.cached()
        try require(saved.entries.isEmpty,"fresh account has no imposed apps")
        let wapp = try PersonalApp.make(kind:"wapp",ref:workspace.id.lowercased() + "/" + app.id,name:app.title,order:2)
        let link = try PersonalApp.make(kind:"web",ref:"https://apps.example.invalid/agent",name:"Manual agent",order:3)
        let site = try PersonalApp.make(kind:"nsite",ref:"https://inventory.ambulando/",name:"Stock",order:4)
        let selected = try [
            PersonalApp.make(kind:"builtin",ref:"goals",name:"Goals"),
            PersonalApp.make(kind:"builtin",ref:"workspace-report",name:"Workspace Report",order:1),
            wapp,link,PersonalApp.make(kind:"builtin",ref:"daily-metrics",name:"Daily Metrics",order:5)
        ]
        // Simulate an older library that omitted both installations and has an offline edit.
        _ = try await library.edit(selected,replacing:saved)
        let napplet = try PersonalApp.make(kind:"napplet",ref:workspace.id.lowercased() + "/stock",name:"Stock count")
        let cached = #"[{"key":"stock","version":1,"revision":1,"bridge_version":1,"title":"Stock count","capabilities":[],"sha256":"fixture"}]"#
        try await store.writer.setState(WorkspaceSync.nappletsKey(connection.id,workspace.id),cached)
        model.sidebarOpen = true
        await settle()
        try require(find(main, "section.toolbox") == nil, "no duplicate Toolbox strip control")
        try press(main, "sidebar.apps"); await settle()
        try require(model.mode == .toolbox && model.toolboxPath.isEmpty, "Apps keeps Toolbox route")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: 760), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil) }
        func mount(_ width: CGFloat) async {
            window.setContentSize(NSSize(width: width, height: width < 500 ? 1200 : 760))
            window.contentView = NSHostingView(rootView: AppsView(workspace: workspace, store: store).environment(model).environment(\.scenePhase, .active))
            window.makeKeyAndOrderFront(nil)
            await settle()
        }
        for width: CGFloat in [390, 1100] {
            let start = ProcessInfo.processInfo.systemUptime
            await mount(width)
            let id = "library." + wapp.id
            try require(find(window, id) != nil, "cached WApp visible offline")
            try require(find(window,"library." + site.id) != nil, "signed pin recovered offline")
            try press(window,"library." + napplet.id)
            try require(model.toolboxPath.last == .webContent(workspaceId:workspace.id,source:.installedNapplet(key:"stock",title:"Stock count")), "installed Napplet route")
            model.toolboxPath = []
            await settle()
            try require(!containsText(window, "Other account app"), "account-scoped WApp projection")
            guard let report = find(window, "library.builtin:workspace-report"), let goals = find(window, "library.builtin:goals") else { throw Failure(description: "built-in cards") }
            let reportFrame = frame(of: report), goalsFrame = frame(of: goals)
            try require(reportFrame.width > 200 && reportFrame.width < width, "bounded adaptive card width")
            try require(width < 500 ? abs(reportFrame.minX - goalsFrame.minX) < 2 : abs(reportFrame.minY - goalsFrame.minY) < 2, "one narrow column, multiple wide columns")
            try press(window, id)
            try require(model.browser.selected?.launchURL?.absoluteString == "https://apps.example.invalid/cached", "existing browser launch")
            try require(find(window, "apps.agent.\(connection.signerNpub)") == nil, "no automatic agent launcher")
            try press(window, "library." + link.id)
            try require(model.browser.selected?.launchURL?.absoluteString == "https://apps.example.invalid/agent", "explicit agent browser launch")
            try press(window, "library.builtin:workspace-report")
            try require(model.toolboxPath.last == .webContent(workspaceId: workspace.id, source: .workspaceReport), "direct native report host")
            model.toolboxPath = []
            await settle()
            try require(find(window,"apps.screening-room") == nil,"no automatic fallback")
            try press(window, "library.builtin:daily-metrics")
            try require(model.toolboxPath.last == .webContent(workspaceId: workspace.id, source: .dailyMetrics), "direct native metrics host")
            model.toolboxPath = []
            await settle()
            try press(window, "library.builtin:goals")
            try require(model.deckPath.last == .workspaceGoals(workspaceId: workspace.id), "existing Goals route")
            model.mode = .toolbox
            await settle()
            try snapshot(window, model: model, name: "apps-hub-\(Int(width))")
            print("APPS_HUB_LAYOUT width=\(width) cachedOfflineMs=\((ProcessInfo.processInfo.systemUptime-start)*1000)")
        }
        window.contentView = NSHostingView(rootView: MacDeckWelcome(workspace: workspace, store: store, compact: false).environment(model))
        await settle()
        try require(!containsText(window, "My Agents") && find(window, "deck.apps.stack") == nil && find(window, "runtime.app") == nil, "Deck welcome has no launcher stacks")
        let kept = try await store.reader.personalWapps(connectionId: connection.id, workspaceId: workspace.id)
        try require(kept.contains { $0.id == app.id }, "moving presentation preserves records")
        await mount(1100)
        guard let installed = model.siteRows.first(where: { $0.id == pin.id }) else { throw Failure(description: "Inventory listing") }
        try model.updateSiteRow(installed, .edit(.init(name: "Stock", destination: "https://inventory.ambulando", detail: "Inventory")))
        await settle()
        try press(window, "library." + site.id)
        for _ in 0..<60 where model.browser.selected?.viewer == nil { try await Task.sleep(for: .milliseconds(100)) }
        try require(model.browser.selected?.viewer?.site.id == pin.id, "edited Inventory opens verified viewer")
        var edited = link
        edited.overrides["destination"] = "https://apps.example.invalid/changed"
        let previous = try await library.cached()
        _ = try await library.edit(previous.entries.map { $0.id == link.id ? edited : $0 },replacing:previous)
        await mount(1100)
        try press(window, "library." + link.id)
        try require(model.browser.selected?.launchURL?.absoluteString == "https://apps.example.invalid/changed", "updated destination")
        guard let staleCard = find(window, "library." + wapp.id) else { throw Failure(description: "cached card before lock") }
        try press(window, "apps.manage"); await settle()
        guard let management = window.attachedSheet else { throw Failure(description: "Manage apps opens a sheet") }
        try require(find(management,"library.add") != nil,"management exposes Add app")
        try require(find(management,"apps.agent." + connection.signerNpub) == nil,"no automatic agent in management")
        for item in [link,site,wapp,napplet] {
            try press(management,"library.edit." + item.id)
            await settle()
            guard let editor = management.attachedSheet else { throw Failure(description:"Shared editor") }
            try require(find(editor,"library.save") != nil,"editable listing")
            try press(editor,"library.cancel")
            await settle()
        }
        let unchanged = try await store.reader.personalWapp(connectionId: connection.id, workspaceId: workspace.id, id: app.id)
        try require(unchanged == app && management.attachedSheet == nil, "Cancel leaves the listing intact")
        try press(management,"library.add"); await settle()
        guard let discovery = management.attachedSheet else { throw Failure(description:"Add app sheet") }
        try require(find(discovery,"library.add.nsite") != nil && find(discovery,"library.add.napplet") != nil, "NSite and Napplet add paths")
        await model.lock(); await settle()
        try require(window.attachedSheet == nil, "lock closes management sheet")
        try require(find(window, "library." + wapp.id) == nil && find(window, "apps.agent.\(connection.signerNpub)") == nil, "lock hides personal launchers")
        let browserCount = model.browser.tabs.count
        let selector = NSSelectorFromString("accessibilityPerformPress")
        typealias PressAction = @convention(c) (AnyObject, Selector) -> Bool
        if staleCard.responds(to: selector) { _ = unsafeBitCast(staleCard.method(for: selector), to: PressAction.self)(staleCard, selector) }
        try require(model.browser.tabs.count == browserCount, "retained stale card cannot launch after lock")
        print("APPS_HUB_PASS sidebar route stripRemoval cachedOffline accountIsolation adaptive3901100 browser manualAgent noAutoAgent signedInventory nativeBuiltins goals deckRemoval recordsPreserved managementInstall lockedStaleLaunchBlocked")
    }

    /// Everyday Apps is a launcher; installation/recovery belongs in Toolbox.
    static func appsPresentationCheck(model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test",
              model.fixture != nil, let workspace = model.selectedWorkspace, let store = model.store else {
            throw Failure(description: "Apps presentation requires isolated Mac Test")
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil) }
        window.contentView = NSHostingView(rootView: VStack {
            RuntimeAppsSection(workspace: workspace, store: store, active: false)
            GenericAppsSection(workspace: workspace, store: store, active: false)
        }.environment(model).frame(width: 600, height: 600))
        window.makeKeyAndOrderFront(nil)
        await settle()
        try require(!containsText(window, "Workspace apps"), "empty runtime section hidden in everyday Apps")
        try require(!containsText(window, "Reconnect a removed app"), "technical recovery hidden in everyday Apps")
        try require(find(window, "generic.add") == nil, "installation control absent from everyday Apps")
        try require(!containsText(window, "NStack HTML File"), "technical installation explanation absent from everyday Apps")
        window.contentView = NSHostingView(rootView: VStack {
            RuntimeAppsSection(workspace: workspace, store: store, active: false, management: true)
            GenericAppsSection(workspace: workspace, store: store, active: false, management: true)
        }.environment(model).frame(width: 600, height: 600))
        await settle()
        try require(containsText(window, "Reconnect a removed app"), "Toolbox retains recovery control")
        try require(find(window, "generic.add") != nil, "Toolbox retains installation control")
        guard let sync = model.sync else { throw Failure(description: "Missing fixture sync") }
        let key = WorkspaceSync.runtimeAppsKey(workspace.id)
        await sync.engine.enqueue(key, priority: .visible, force: true) {
            throw TowerError.http(status: 403, code: "fixture", stage: "runtime apps")
        }
        for _ in 0..<50 {
            if model.syncError(forKey: key) != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(model.syncError(forKey: key) != nil, "fixture app-list error reached selected sync status")
        window.contentView = NSHostingView(rootView: RuntimeAppsSection(workspace: workspace, store: store, active: false)
            .environment(model).frame(width: 600, height: 600))
        await settle()
        try require(containsText(window, "Apps could not refresh."), "empty failed list remains visibly different from no apps")
        try require(find(window, "runtime.retry") != nil, "empty failed list offers retry")
        try require(!containsText(window, "Reconnect a removed app"), "failed list does not restore technical recovery clutter")
        await sync.engine.cancel(key)
        print("PASS: Mac empty Apps launcher has no unsolicited setup or recovery controls; Toolbox retains both; failed app discovery stays visible with retry")
    }

    /// Real native Apps/view/sandbox/Sync/store with signed synthetic backend responses.
    static func runtimeNappletCheck(model: AppModel) async throws {
        try require(Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test" && NappletRuntimeFixture.enabled,"isolated post-build Test scenario")
        guard let w = model.selectedWorkspace, let c = model.connection, let sync = model.sync, let store = model.store, let fixture = model.fixture else { throw Failure(description:"fixture context") }
        let root = try fixture.tower.runtimeNapplet.scenario(), apps = root["apps"] as! [[String:Any]]
        let widgets = root["widgets"] as? Bool == true
        try require(apps.count == (widgets ? 3 : 2), "post-build cartridge count")
        try await sync.refreshRuntimeApps(c,w)
        let context = try sync.runtimeContext(c,w)
        let installations = try await store.reader.runtimeApps(connection:c,workspace:w,context:context)
        try require(installations.count == apps.count,"requester-only Apps discovery projects both arbitrary installations")
        let trust = NappletRuntimeTrust()
        if widgets && ProcessInfo.processInfo.arguments.contains("-AmbulandoWidgetRestore") {
            let manager = MacDesktopWidgets.shared
            for _ in 0..<300 {
                if manager.windows.count == 3 && manager.windows.values.allSatisfy({ $0.runtime?.page?.ready == true }) { break }
                try await Task.sleep(for: .milliseconds(40))
            }
            try require(manager.windows.count == 3 && manager.windows.values.allSatisfy {
                $0.level == .floating && $0.frame.width == 382 && $0.runtime?.page?.ready == true
            }, "restore verified and ready widgets after restart")
            if root["live"] as? Bool == true {
                let id = apps[1]["id"] as! String
                guard let installation = installations.first(where: { $0.id == id }),
                      let view = manager.windows[id]?.runtime?.page?.webView else {
                    throw Failure(description: "restored tracker")
                }
                let grant = MacNappletNetwork.key(context, connection: c.id, publisher: installation.publisher, id: id)
                defer { MacNappletNetwork.forget(grant) }
                try require(MacNappletNetwork.decision(grant) == true, "grant survived restart")
                try require(MacNappletNetwork.selection(grant, now: Date()).title == MacNappletNetwork.Choice.week.rawValue,
                            "seven-day choice survived restart in its last day")
                try await probe(view)
                print("NETWORK_RESTORE_PASS")
            }
            guard let main = NSApp.windows.first(where: { find($0, "fixture.banner") != nil }) else {
                throw Failure(description: "main window before close")
            }
            main.performClose(nil)
            await settle()
            try require(!main.isVisible && manager.windows.values.allSatisfy { $0.isVisible && $0.runtime?.page?.ready == true },
                        "widgets remain active with main window closed")
            manager.openMain?()
            await settle()
            try require(NSApp.windows.contains { $0.isVisible && find($0, "fixture.banner") != nil }, "reopen main from widget")
            let key = MacDesktopWidgets.storageKey(context, connection: c.id)
            for widget in Array(manager.windows.values) { manager.remove(widget) }
            try require(manager.windows.isEmpty, "remove restored widgets")
            UserDefaults.standard.removeObject(forKey: key)
            for app in installations { try trust.forget(context: context, publisher: app.publisher, napplet: app.id) }
            print("DESKTOP_RESTORE_PASS")
            return
        }
        for app in installations { try trust.forget(context:context,publisher:app.publisher,napplet:app.id) }
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:430,height:720),styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false; defer { window.orderOut(nil) }
        func web(_ view: NSView?) -> WKWebView? {
            if let view = view as? WKWebView { return view }
            for child in view?.subviews ?? [] { if let found = web(child) { return found } }; return nil
        }
        func mount<V:View>(_ view: V) async {
            window.contentView = NSHostingView(rootView:view.environment(model).environment(\.scenePhase,.active).frame(width:430,height:720).id(UUID()))
            window.makeKeyAndOrderFront(nil); await settle()
        }
        func history(_ id: String) throws -> [[String:Any]] {
            let state = try fixture.tower.runtimeNapplet.scenario(), rows = state["apps"] as! [[String:Any]]
            return rows.first { $0["id"] as? String == id }?["history"] as? [[String:Any]] ?? []
        }
        func consentControls(_ web: WKWebView, expected: String, timed: Bool = false) async throws -> (NSPopUpButton, NSButton) {
            func descendants(_ view: NSView) -> [NSView] {
                [view] + view.subviews.flatMap(descendants)
            }
            for _ in 0..<100 {
                if web.window?.attachedSheet != nil { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard let content = web.window?.attachedSheet?.contentView else { throw Failure(description: "internet sheet") }
            let controls = descendants(content)
            guard let choices = controls.compactMap({ $0 as? NSPopUpButton }).first,
                  choices.titleOfSelectedItem == expected,
                  let button = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Confirm" })
            else { throw Failure(description: "internet consent controls") }
            if timed {
                let text = controls.compactMap { ($0 as? NSTextField)?.stringValue }.joined()
                try require(text.contains("Expires") && text.contains("remaining"), "visible expiry")
            }
            return (choices, button)
        }
        func probe(_ web: WKWebView, confirm: Bool = false) async throws {
            for _ in 0..<100 {
                if let frame = (web.navigationDelegate as? NappletPage)?.bundleFrame,
                   let state = try? await web.callAsyncJavaScript("""
                       if(!document.querySelector('#refresh'))return null;
                       return [document.hidden,typeof window.runtime?.network?.fetch,document.querySelector('#status').innerText,typeof refresh].join(' ')
                       """, in: frame, contentWorld: .page) as? String {
                    print("TRACKER_STATE", state)
                    if state.hasPrefix("true "), ProcessInfo.processInfo.arguments.contains("-AmbulandoWidgetLockedConsole") {
                        _ = try await web.callAsyncJavaScript("""
                            Object.defineProperty(document,'hidden',{value:false,configurable:true});
                            document.dispatchEvent(new Event('visibilitychange'));return true
                            """, in: frame, contentWorld: .page)
                        print("TRACKER_SIMULATED_VISIBILITY locked console")
                    }
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            if confirm {
                let (choices, button) = try await consentControls(web, expected: MacNappletNetwork.Choice.forever.rawValue)
                try require(choices.itemTitles == MacNappletNetwork.Choice.allCases.map(\.rawValue), "new consent choices")
                button.performClick(nil)
            }
            var status = ""
            for _ in 0..<400 {
                try await Task.sleep(for: .milliseconds(100))
                guard let frame = (web.navigationDelegate as? NappletPage)?.bundleFrame else { continue }
                status = try await web.callAsyncJavaScript("""
                    return ['#status','h1','#stamp'].map(s=>document.querySelector(s)?.innerText).join(' ')
                    """, in: frame, contentWorld: .page) as? String ?? ""
                if status.contains("Auto-refresh") {
                    print("TRACKER_LIVE",status)
                    return
                }
                if status.contains("failed") || status.contains("unavailable") { break }
            }
            throw Failure(description: "tracker did not refresh: " + status)
        }
        for (index,app) in apps.enumerated() {
            let id = app["id"] as! String, collection = app["collection"] as! String
            await mount(RuntimeAppsSection(workspace:w,store:store,cards:true))
            for _ in 0..<100 { if find(window,"runtime.app." + id) != nil { break }; try await Task.sleep(for:.milliseconds(30)) }
            try require(find(window,"runtime.app." + id) != nil,"arbitrary runtime Apps entry")
            try require(!containsText(window, "Reconnect a removed app"), "installed app launcher has no recovery form")
            await mount(NappletRuntimeView(workspace:w,id:id))
            for _ in 0..<200 { if find(window,"runtime.approve") != nil { break }; try await Task.sleep(for:.milliseconds(30)) }
            try press(window,"runtime.approve")
            var page: WKWebView?
            for _ in 0..<300 { if let v = web(window.contentView), (try? await v.evaluateJavaScript("document.getElementById('napplet')!==null")) as? Bool == true { page = v; break }; try await Task.sleep(for:.milliseconds(30)) }
            guard let page else { throw Failure(description:"approved WK host") }
            let live = index == 1 && root["live"] as? Bool == true
            var saved: [[String:Any]] = []
            if live {
                try await probe(page, confirm: true)
            } else {
                // Initial list must finish before the one-in-flight bridge admits Save.
                let resultKey = WorkspaceSync.runtimeKey(c,w) + ":result:" + id + ":" + collection
                for _ in 0..<200 { if try await store.reader.state(resultKey) != nil { break }; try await Task.sleep(for:.milliseconds(30)) }
                _ = try await page.evaluateJavaScript("window.runtimeRequests=[];addEventListener('message',e=>window.runtimeRequests.push(e.data));true")
                _ = try await page.evaluateJavaScript("document.getElementById('napplet').contentWindow.postMessage({command:'save'},'*');true")
                for _ in 0..<200 { if try history(id).count == 1 { break }; try await Task.sleep(for:.milliseconds(30)) }
                saved = try history(id)
                if saved.count != 1 {
                    print("RUNTIME_DEBUG localResult=\(try await store.reader.state(resultKey) ?? "nil")")
                    print("RUNTIME_DEBUG requests=\(String(describing:try? await page.evaluateJavaScript("JSON.stringify(window.runtimeRequests)")))")
                    dump(window)
                }
                try require(saved.count == 1,"v3 native save confirmed through signed Sync transport")
                let result = try await store.reader.state(resultKey) ?? ""
                try require(result.contains("false") && result.contains("zero"),"native local store confirms false/zero record data")
            }
            if widgets {
                let manager = MacDesktopWidgets.shared
                let owner = model.fileNappletNavigationOwner
                manager.push(id)
                guard let widget = manager.windows[id] else { throw Failure(description: "widget creation") }
                for _ in 0..<300 {
                    if let v = web(widget.contentView),
                       (try? await v.evaluateJavaScript("!!document.getElementById('napplet')")) as? Bool == true { break }
                    try await Task.sleep(for: .milliseconds(30))
                }
                guard let view = web(widget.contentView) else { throw Failure(description: "widget WKWebView") }
                try require(view !== page && !view.configuration.websiteDataStore.isPersistent, "private widget session")
                try require(!widget.isOpaque && !widget.styleMask.contains(.titled) && widget.styleMask.contains(.resizable)
                            && widget.canBecomeKey && widget.level.rawValue < NSWindow.Level.normal.rawValue, "desktop window policy")
                try require(owner == model.fileNappletNavigationOwner, "main navigation guard preserved")
                if live,
                   let installation = installations.first(where: { $0.id == id }) {
                    typealias Net = MacNappletNetwork
                    let key = Net.key(context, connection: c.id, publisher: installation.publisher, id: id)
                    var retain = false
                    defer { if !retain { Net.forget(key) } }
                    try await probe(view)
                    guard let frame = (view.navigationDelegate as? NappletPage)?.bundleFrame else {
                        throw Failure(description: "tracker frame")
                    }
                    let check = """
                        const get=window.runtime.network.fetch;
                        const url='https://api.coingecko.com/api/v3/simple/price?ids=bitcoin&vs_currencies=usd,aud&include_last_updated_at=true&include_24hr_change=true';
                        const results=await Promise.allSettled(['http://example.com','https://127.0.0.1','https://user@example.com'].map(u=>get(u)));
                        if(results.some(r=>r.status!=='rejected'))return false;
                        const r=await get(url,{method:'GET'});
                        return r instanceof Response && r.ok && r.status===200 && JSON.parse(await r.text()).bitcoin.usd>0
                        """
                    let ok = try await view.callAsyncJavaScript(check, in: frame, contentWorld: .page)
                    try require(ok as? Bool == true, "GET Response, text, repeat and blocked destinations")
                    func review(_ web: WKWebView, _ expected: String, timed: Bool = false) async throws {
                        let deadline = UserDefaults.standard.double(forKey: key)
                        (web.navigationDelegate as? NappletPage)?.network?.review()
                        let (_, button) = try await consentControls(web, expected: expected, timed: timed)
                        button.performClick(nil)
                        await settle()
                        try require(UserDefaults.standard.double(forKey: key) == deadline, "unchanged review preserves deadline")
                        print("REVIEW_PASS", expected, deadline)
                    }
                    try await review(page, Net.Choice.forever.rawValue)
                    let now = Date()
                    Net.save(.week, key: key, now: now.addingTimeInterval(-6.5 * 86400))
                    try await review(view, Net.Choice.week.rawValue, timed: true)
                    Net.forget(key)
                    for seconds in [3600.0, 172800.0] {
                        UserDefaults.standard.set(now.timeIntervalSince1970 + seconds, forKey: key)
                        try await review(page, seconds > 86400 ? Net.Choice.week.rawValue : "Keep current timed access", timed: true)
                    }
                    for (choice, seconds) in [(Net.Choice.day,86400.0),(.week,604800.0)] {
                        Net.save(choice, key: key, now: now)
                        try await review(page, choice.rawValue, timed: true)
                        try require(Net.selection(key, now: now.addingTimeInterval(seconds)).title == nil, "expired grant needs new consent")
                        try require(Net.decision(key, now: now.addingTimeInterval(seconds-1)) == true &&
                                    Net.decision(key, now: now.addingTimeInterval(seconds)) == nil, "grant expires")
                    }
                    try require(Net.decision(Net.key(context, connection: c.id, publisher: installation.publisher, id: id+"2")) == nil, "isolated grant")
                    Net.save(.deny, key: key)
                    try await review(view, Net.Choice.deny.rawValue)
                    let denied = try await view.callAsyncJavaScript("""
                        try { await window.runtime.network.fetch('https://example.com');return false }
                        catch(e){return e.message.includes('denied')}
                        """, in: frame, contentWorld: .page)
                    try require(denied as? Bool == true, "revoked access")
                    if ProcessInfo.processInfo.arguments.contains("-AmbulandoWidgetRun") {
                        (page.navigationDelegate as? NappletPage)?.network?.review()
                        let (choices, confirm) = try await consentControls(page, expected: Net.Choice.deny.rawValue)
                        choices.selectItem(withTitle: Net.Choice.day.rawValue)
                        confirm.performClick(nil)
                        await settle()
                        try await review(view, Net.Choice.day.rawValue, timed: true)
                        Net.save(.week, key: key, now: Date().addingTimeInterval(-6.5 * 86400))
                        retain = true
                    }
                    print("NETWORK_PASS Apps Desktop expiry denial revocation isolation")
                }
                widget.toggleLevel()
                widget.setContentSize(NSSize(width: 382, height: 296))
                NSApp.activate(ignoringOtherApps: true)
                widget.makeKeyAndOrderFront(nil)
                await settle()
                try require(widget.level == .floating && widget.makeFirstResponder(view), "floating keyboard focus")
                try require(manager.windows.count == index + 1, "simultaneous apps")
                if index == 2 && !widget.isKeyWindow && ProcessInfo.processInfo.arguments.contains("-AmbulandoWidgetLockedConsole") {
                    print("WIDGET_KEYBOARD_SKIPPED locked console, first responder only")
                } else if index == 2 {
                    // Focus the fixture input inside its opaque sandbox and send a native key to this window.
                    _ = try await view.evaluateJavaScript("""
                        window.typed = '';
                        addEventListener('message', e => { if (e.data?.typed) window.typed = e.data.typed });
                        true
                        """)
                    let point = view.convert(NSPoint(x: 90, y: view.isFlipped ? 105 : view.bounds.height - 105), to: nil)
                    for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        if let click = NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: widget.windowNumber,
                            context: nil, eventNumber: 1, clickCount: 1, pressure: 1) { widget.sendEvent(click) }
                    }
                    await settle()
                    try require(widget.isKeyWindow, "keyboard check requires an active widget window")
                    guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: widget.windowNumber,
                        context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)
                    else { throw Failure(description: "keyboard event") }
                    widget.sendEvent(event)
                    await settle()
                    _ = try await view.evaluateJavaScript("document.getElementById('napplet').contentWindow.postMessage({command:'typed'}, '*'); true")
                    await settle()
                    let typed = try await view.evaluateJavaScript("window.typed") as? String
                    try require(typed == "a", "Ask Rick widget receives keyboard input")
                }
                print("WIDGET_PASS", widget.title)
                continue
            }
            try fixture.tower.runtimeNapplet.update(id)
            // The active production view checks for publisher updates; no host rebuild or reinstall.
            var updatedPage: WKWebView?
            for _ in 0..<1500 {
                if let v = web(window.contentView), v !== page, (try? await v.evaluateJavaScript("document.getElementById('napplet')!==null")) as? Bool == true { updatedPage = v; break }
                try await Task.sleep(for:.milliseconds(30))
            }
            guard let updatedPage else { throw Failure(description:"automatic within-access update did not mount") }
            _ = try await updatedPage.evaluateJavaScript("addEventListener('message',e=>{if(e.data?.probe)window.runtimeProbe=e.data.probe});true")
            var rendered = false
            for _ in 0..<300 {
                _ = try await updatedPage.evaluateJavaScript("document.getElementById('napplet').contentWindow.postMessage({command:'probe'},'*');true")
                try await Task.sleep(for:.milliseconds(30))
                if let probe = try? await updatedPage.evaluateJavaScript("window.runtimeProbe") as? [String:Any], probe["loaded"] as? Bool == true,
                   (probe["ui"] as? String)?.hasPrefix("Updated") == true, (probe["rendered"] as? String)?.contains(id) == true { rendered = true; break }
            }
            try require(rendered,"updated arbitrary frame displays retained data after ready response")
            try require(find(window,"runtime.approve") == nil,"code-only update does not ask again")
            try require(try JSONSerialization.data(withJSONObject:history(id),options:.sortedKeys) == JSONSerialization.data(withJSONObject:saved,options:.sortedKeys),"immutable record history retained across code update")
            if index == 0, let destination = root["screenshot"] as? String {
                await settle()
                let image = try await updatedPage.takeSnapshot(configuration:nil)
                if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data:tiff), let png = rep.representation(using:.png,properties:[:]) { try png.write(to:URL(fileURLWithPath:destination)) }
            }
            await mount(Text("Context closed"))
            for _ in 0..<100 { if updatedPage.superview == nil { break }; try await Task.sleep(for:.milliseconds(10)) }
            try require(updatedPage.superview == nil,"context teardown removes WK private frame")
            print("RUNTIME_CARTRIDGE_PASS \(id) Apps consent signedSave autoUpdate noReconsent historyRetained teardown")
        }
        try require(try history(apps[0]["id"] as! String).count == 1 && history(apps.last!["id"] as! String).count == 1,"independent napplet histories")
        if widgets {
            let manager = MacDesktopWidgets.shared
            let key = MacDesktopWidgets.storageKey(context, connection: c.id)
            try require(key != MacDesktopWidgets.storageKey(context, connection: "other"), "connection isolation")
            let data = try JSONDecoder().decode([WidgetPlacement].self, from: UserDefaults.standard.data(forKey: key) ?? Data())
            try require(data.count == 3 && data.allSatisfy { $0.floating && $0.frame.width == 382 }, "placement round trip")
            let screen = CGRect(x: -1280, y: 0, width: 1280, height: 800)
            let lost = WidgetPlacement(app: "lost", frame: CGRect(x: 3000, y: 900, width: 2000, height: 400))
            try require(screen.contains(lost.fitted(to: [screen])), "disconnected display recovery")
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoWidgetRun") {
                UserDefaults.standard.synchronize()
                print("DESKTOP_WIDGETS_PASS retained for restart")
                return
            }
            for window in Array(manager.windows.values) { manager.remove(window) }
            try require(manager.windows.isEmpty, "remove all widget windows")
            UserDefaults.standard.removeObject(forKey: key)
            print("DESKTOP_WIDGETS_PASS")
            return
        }
        print("RUNTIME_NATIVE_PASS twoPostBuildBundles nativeApps v3Sandbox signedSync localStore CAS autoUpdate dataHistoryRetained teardown syntheticBackend")
    }
}
#endif
