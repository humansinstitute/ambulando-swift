import AppKit
import AmbulandoCore

/// One instance per mounted document. Apps and Desktop share decisions and a single consent sheet.
@MainActor
final class MacNappletNetwork {
    enum Choice: String, CaseIterable {
        case forever = "Yes forever", day = "Yes 1 day", week = "Yes 7 days", deny = "No"
    }
    static func key(_ c: NappletRuntimeContext, connection: String, publisher: String, id: String) -> String {
        "napplet.internet.v1." + WorkspaceBoundary.digest([connection,c.origin,c.tower,c.service,c.workspace,c.app,c.viewer,publisher,id])
    }
    static func decision(_ key: String, now: Date = Date()) -> Bool? {
        guard let until = UserDefaults.standard.object(forKey: key) as? Double else { return nil }
        if until == 0 { return false }
        return until > now.timeIntervalSince1970 ? true : nil
    }
    static func save(_ choice: Choice, key: String, now: Date = Date()) {
        let until: Double
        switch choice {
        case .deny: until = 0
        case .forever: until = Date.distantFuture.timeIntervalSince1970
        case .day, .week: until = now.timeIntervalSince1970 + (choice == .day ? 86400 : 604800)
        }
        UserDefaults.standard.set(until, forKey: key)
        NotificationCenter.default.post(name: changed, object: key)
    }
    private static let changed = Notification.Name("NappletInternetChanged")
    private static var waiting: [String:[(Bool) -> Void]] = [:]
    private let key: String
    private let title: String
    private let current: () -> Bool
    weak var page: NappletPage?
    private var active = Set<String>()
    private var gates = [String:TransferGate]()
    private var sheet: NSWindow?
    private var observer: NSObjectProtocol?

    init(key: String, title: String, current: @escaping () -> Bool) {
        self.key = key
        self.title = title
        self.current = current
        observer = NotificationCenter.default.addObserver(forName: Self.changed, object: nil, queue: .main) { [weak self] note in
            guard note.object as? String == key else { return }
            MainActor.assumeIsolated { self?.cancelTransfers() }
        }
    }
    private func cancelTransfers() {
        for gate in gates.values { gate.stop() }
        gates.removeAll()
    }
    func close() {
        page = nil
        cancelTransfers()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let sheet { sheet.sheetParent?.endSheet(sheet, returnCode: .cancel) }
    }
    func review() { ask(review: true) { _ in } }
    private func ask(review: Bool = false, _ reply: @escaping (Bool) -> Void) {
        if !review, let allowed = Self.decision(key) { reply(allowed); return }
        guard current(), let page else { reply(false); return }
        // A replacement page can finish its handshake just before SwiftUI mounts it.
        guard let window = page.webView?.window else {
            Task { [weak self, weak page] in
                for _ in 0..<100 {
                    guard let page, page.visible else { return }
                    if page.webView?.window != nil { self?.ask(review: review, reply); return }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                reply(false)
            }
            return
        }
        if Self.waiting[key] != nil { Self.waiting[key]?.append(reply); return }
        Self.waiting[key] = [reply]
        let alert = NSAlert()
        alert.messageText = "Can access internet?"
        alert.informativeText = "\(title) can send data to any public HTTPS site, including from the desktop widget. Change this in Internet Access."
        let choices = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 28))
        choices.addItems(withTitles: Choice.allCases.map(\.rawValue))
        choices.selectItem(at: Self.decision(key) == false ? 3 : 0)
        alert.accessoryView = choices
        alert.addButton(withTitle: "Confirm")
        alert.addButton(withTitle: "Cancel")
        sheet = alert.window
        alert.beginSheetModal(for: window) { [weak self, key] result in
            self?.sheet = nil
            let replies = Self.waiting.removeValue(forKey: key) ?? []
            let confirmed = result == .alertFirstButtonReturn && self?.page != nil && self?.current() == true
            if confirmed { Self.save(Choice.allCases[choices.indexOfSelectedItem], key: key) }
            for reply in replies { reply(confirmed && Self.decision(key) == true) }
        }
    }
    static func permitted(_ url: String) -> Bool {
        guard url.utf8.count <= 4096, url.utf8.allSatisfy({ (33...126).contains($0) }),
              url.hasPrefix("https://"), !url.contains("\\"), !url.contains("#"),
              let authority = url.dropFirst(8).split(omittingEmptySubsequences: false, whereSeparator: { $0 == "/" || $0 == "?" }).first,
              authority.wholeMatch(of: /[A-Za-z0-9.-]+(:443)?/) != nil,
              let host = URLComponents(string: url)?.host?.lowercased(), host.contains("."),
              !host.hasSuffix("."), !host.hasSuffix(".local"), !host.hasSuffix(".localhost") else { return false }
        return true
    }
    func receive(_ body: [String:String]) {
        guard let page, page.visible, current(), body["session"] == page.session,
              let id = body["id"], UUID(uuidString: id) != nil, !active.contains(id) else { return }
        page.ready = true
        guard active.count < 6, body.count == 4, let url = body["url"], Self.permitted(url) else {
            finish(id); return
        }
        active.insert(id)
        let deadline = ContinuousClock.now + .seconds(90)
        ask { [weak self] allowed in
            if allowed && ContinuousClock.now < deadline { self?.start(id, url) }
            else { self?.finish(id) }
        }
    }
    private func start(_ id: String, _ url: String) {
        guard page != nil, current(), Self.decision(key) == true else { finish(id); return }
        let gate = TransferGate()
        gate.pointer.pointee.deadline = UserDefaults.standard.double(forKey: key)
        gates[id] = gate
        Task { [weak self] in
            let response = await Task.detached(priority: .utility) {
                let request = APIRequest(url: url, method: "GET", headers: ["User-Agent": "Ambulando-Mac/1.0 (Napplet runtime)"], data: Data())
                guard let (status, bytes, _) = request.send(gate, limit: 1_048_576) else { return (0,"") }
                return (status,bytes.base64EncodedString())
            }.value
            guard let self else { return }
            if gates.removeValue(forKey: id) === gate, Self.decision(key) == true {
                finish(id, status: response.0, data: response.1, denied: false)
            } else { finish(id) }
        }
    }
    private func finish(_ id: String, status: Int = 0, data: String = "", denied: Bool = true) {
        active.remove(id)
        guard let page, page.visible, current() else { return }
        page.send(["type":"napplet-network-result","session":page.session,"id":id,"status":status,"data":data,"denied":denied])
    }

    static let script = """
    (()=>{
      const pending=new Map();
      addEventListener('message',e=>{
        const d=e.data;
        if(e.source!==parent||d?.type!=='napplet-network-result'||d.session!==window.nappletSession)return;
        const p=pending.get(d.id);if(!p)return;
        clearTimeout(p.timer);pending.delete(d.id);
        if(!d.status)return p.reject(new TypeError(d.denied?'Internet access denied':'Network request failed'));
        const body=[204,205,304].includes(d.status)?null:Uint8Array.from(atob(d.data),c=>c.charCodeAt(0));
        p.resolve(new Response(body,{status:d.status}));
      });
      addEventListener('pagehide',()=>{
        for(const p of pending.values()){clearTimeout(p.timer);p.reject(new TypeError('Document closed'))}
        pending.clear();
      },{once:true});
      window.runtime={network:{fetch:(url,options={})=>new Promise((resolve,reject)=>{
        if(typeof url!=='string'||url.length>4096||pending.size>=6||
           Object.keys(options).some(k=>k!=='method')||(options.method??'GET')!=='GET')throw new TypeError('Expected HTTPS GET');
        const id=crypto.randomUUID();
        const timer=setTimeout(()=>{pending.delete(id);reject(new TypeError('Network request timed out'))},90000);
        pending.set(id,{resolve,reject,timer});
        parent.postMessage({type:'napplet-network',session:window.nappletSession,id,url},'*');
      })}};
    })();
    """
}
