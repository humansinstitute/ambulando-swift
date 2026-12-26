import AmbulandoCore
import WebKit

/// The caller supplies a capability scoped to one verified file and viewer.
/// No handler is installed for arbitrary HTML, naplets or unverified files.
@MainActor
final class QuickDataPort: NSObject, WKScriptMessageHandlerWithReply {
    private let bridge: QuickDataBridge
    private weak var view: WKWebView?
    private var inflight: [UUID: Task<Void, Never>] = [:]

    init(bridge: QuickDataBridge) { self.bridge = bridge }

    func install(on view: WKWebView) {
        precondition(self.view == nil)
        self.view = view
        let controller = view.configuration.userContentController
        controller.addScriptMessageHandler(self, contentWorld: .page, name: "ambQuickData")
        controller.addUserScript(WKUserScript(source: Self.bootstrap,
                                               injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    func invalidate() {
        view?.configuration.userContentController.removeScriptMessageHandler(forName: "ambQuickData", contentWorld: .page)
        view = nil
        for task in inflight.values { task.cancel() }
        inflight.removeAll()
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard let view, message.webView === view, message.frameInfo.isMainFrame,
              message.name == "ambQuickData", let body = message.body as? String,
              body.utf8.count <= 65536, inflight.count < 32 else {
            replyHandler(nil, "Quick Data unavailable")
            return
        }
        let id = UUID()
        inflight[id] = Task { [weak view] in
            defer { inflight[id] = nil }
            guard let view, self.view === view else { replyHandler(nil, "Document closed"); return }
            let response = await bridge.handle(body)
            guard self.view === view else { replyHandler(nil, "Document closed"); return }
            replyHandler(response, nil)
        }
    }

    // Same request API and revision tracking as Android, adapted to WebKit promises.
    static let bootstrap = #"""
(() => {
const port = {postMessage(body) {
  const {seq} = JSON.parse(body)
  window.webkit.messageHandlers.ambQuickData.postMessage(body).then(
    data => port.onmessage({data}),
    () => port.onmessage({data: JSON.stringify({seq, error:'Quick Data unavailable'})})
  )
}};
// Inject at document start with a per-document WebMessagePort.
(port => {
  const pending = new Map()
  const versions = new Map()
  let sequence = 0
  port.onmessage = ({data}) => {
    const reply = JSON.parse(data)
    const job = pending.get(reply.seq)
    if (!job) return
    pending.delete(reply.seq)
    clearTimeout(job.timer)
    if (reply.error) job.reject(new Error(reply.error))
    else job.resolve(reply.result)
  }
  function call(request) {
    return new Promise((resolve, reject) => {
      if (pending.size >= 32) throw new Error('Quick Data busy')
      const seq = ++sequence
      const body = JSON.stringify({...request, seq})
      const timer = setTimeout(() => {
        pending.delete(seq)
        reject(new Error('Save status unknown. Refresh Quick Data.'))
      }, 15000)
      pending.set(seq, {resolve, reject, timer})
      try { port.postMessage(body) }
      catch (error) {
        clearTimeout(timer)
        pending.delete(seq)
        reject(error)
      }
    })
  }
  function remember(key, row) {
    const version = row?.version ?? 0
    if (version >= (versions.get(key) ?? 0)) versions.set(key, version)
    return row
  }
  async function get(key) {
    return remember('key/' + key, await call({op:'get', key}))?.data
  }
  function collection(collection) {
    const cache = id => JSON.stringify([collection, id])
    function track(row) { return remember(cache(row.id), row) }
    return {
      list: async () => (await call({op:'list', collection})).map(track),
      add: async data => track(await call({op:'add', collection, data})),
      update: async (id, data) => track(await call({
        op:'update', collection, id, data, version:versions.get(cache(id))
      })),
      delete: async id => {
        await call({op:'delete', collection, id, version:versions.get(cache(id))})
        versions.delete(cache(id))
      }
    }
  }
  window.ambulando ??= {}
  window.ambulando.data = {
    get, collection,
    list: async () => (await call({op:'list'})).map(row => remember('key/' + row.key, row)),
    async set(key, data) {
      const slot = 'key/' + key
      if (!versions.has(slot)) await get(key)
      return remember(slot, await call({op:'set', key, data, version:versions.get(slot)})).data
    }
  }
})
(port)
})()
"""#
}
