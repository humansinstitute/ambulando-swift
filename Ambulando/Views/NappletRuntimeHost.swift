import AmbulandoCore
import SwiftUI

/// The view supplies Sync commands; the sandbox never receives a signer or a network client.
@MainActor @Observable
final class NappletRuntimeHost {
    private(set) var page: NappletPage?
    private(set) var dirty = false
    private(set) var busy = false
    private(set) var failure: String?
    private var generation = UUID()
    private var closed = false
    private var task: Task<Void,Never>?
    private var deadline: Task<Void,Never>?
    private var observedReads: [String: (NappletRuntimeRequest, Data)] = [:]
    let manifest: NappletRuntimeManifest
    let html: String
    let authorize: () async throws -> Void
    let cachedRead: (NappletRuntimeRequest) async -> Data?
    let command: (NappletRuntimeRequest) async throws -> Data
    /// Capability operations are never answered from the offline read cache.
    let bridge: (NappletRuntimeRequest) async throws -> Data
    /// Validates a media handle and schedules the host-owned player; returns once it is scheduled.
    let present: (String) async throws -> Void
    #if os(macOS)
    var network: MacNappletNetwork?
    #endif
    var onDestroy: () -> Void = {}
    init(html: String, manifest: NappletRuntimeManifest, authorize: @escaping () async throws -> Void,
         cachedRead: @escaping (NappletRuntimeRequest) async -> Data? = { _ in nil },
         command: @escaping (NappletRuntimeRequest) async throws -> Data,
         bridge: @escaping (NappletRuntimeRequest) async throws -> Data = { _ in throw NappletBridgeFailure.unavailable },
         present: @escaping (String) async throws -> Void = { _ in throw NappletBridgeFailure.unavailable }) {
        self.html = html; self.manifest = manifest; self.authorize = authorize; self.cachedRead = cachedRead; self.command = command
        self.bridge = bridge; self.present = present
    }
    func open() {
        guard !closed else { return }
        if let reason = manifest.unsupportedReason { failure = reason; return }
        let p = NappletPage(html:html,manifest:manifest) { [weak self] in self?.receive($0) ?? false }
        p.didFail = { [weak self] reason in self?.destroy(reason) }
        #if os(macOS)
        p.network = network
        network?.page = p
        #endif
        page = p; p.visible = true; p.install()
    }
    func destroy(_ reason: String? = nil) {
        closed = true; generation = UUID(); task?.cancel(); deadline?.cancel(); task = nil; deadline = nil
        #if os(macOS)
        network?.close()
        network = nil
        #endif
        page?.destroy(); page = nil; dirty = false; busy = false; failure = reason
        let done = onDestroy; onDestroy = {}; done()
    }
    /// Reports the outcome of a presentation the frame requested. Dropped once the document is gone.
    func mediaEvent(handle: String, state: String, code: String? = nil) {
        guard !closed, let page else { return }
        var event: [String: Any] = ["type":"wingman-napplet-event","version":3,"session":page.session,"event":"media","handle":handle,"state":state]
        if let code { event["code"] = code }
        page.send(event)
    }
    func refreshReads() async throws -> Bool {
        guard !closed, !dirty, !busy else { return false }
        let expected = generation
        var changed = false
        for (_, pair) in observedReads {
            try await authorize()
            let bytes = try await command(pair.0)
            guard !closed, !dirty, !busy, generation == expected else { return false }
            changed = changed || bytes != pair.1
        }
        return changed
    }
    @discardableResult func receive(_ request: NappletRuntimeRequest) -> Bool {
        guard !closed, !busy, let page else { return false }
        if request.operation == "dirty" { dirty = request.dirty == true; return true }
        if request.capability != nil { return receiveCapability(request, page: page) }
        busy = true
        let epoch = generation
        deadline = Task { [weak self] in
            try? await Task.sleep(for:.seconds(45)); guard !Task.isCancelled else { return }
            guard let self else { return }
            task?.cancel(); busy = false
            page.send(["type":"wingman-napplet-result","version":3,"session":page.session,"requestId":request.id,"status":"error","code":"unavailable","message":"Operation could not be confirmed. No automatic retry was made."])
        }
        task = Task { [weak self, weak page] in
            guard let self, let page else { return }
            do {
                let result: Data
                if let cached = await cachedRead(request) { result = cached }
                else {
                    try await authorize()
                    result = try await command(request)
                    try await authorize()
                }
                guard !Task.isCancelled, !closed, generation == epoch, self.page === page else { return }
                // Canonical object result bytes retain scalar-distinct JSON object keys.
                let value = try GenericJSON.canonicalData(result)
                page.sendRuntime(["type":"wingman-napplet-result","version":3,"session":page.session,"requestId":request.id,"status":"ready"],result:value)
                if ["list", "get"].contains(request.operation) {
                    let key = [request.operation, request.collection ?? "", request.record ?? "", String(request.limit ?? 0), request.cursor ?? ""].joined(separator: "|")
                    observedReads[key] = (request, value)
                }
                if ["create","update","delete"].contains(request.operation) { dirty = false }
                busy = false; deadline?.cancel()
            } catch {
                guard !Task.isCancelled, !closed, generation == epoch, self.page === page else { return }
                if CachedContentFailure.invalidates(error) { destroy("Access was revoked or the napplet is unavailable."); return }
                var code = "unavailable"
                if case TowerError.http(let status,_,_) = error, status == 409 { code = "conflict" }
                page.send(["type":"wingman-napplet-result","version":3,"session":page.session,"requestId":request.id,"status":"error","code":code,"message":code == "conflict" ? "A newer record revision exists. Refresh before saving." : "Operation could not be confirmed. No automatic retry was made."])
                busy = false; deadline?.cancel()
            }
        }
        return true
    }
    private func receiveCapability(_ request: NappletRuntimeRequest, page: NappletPage) -> Bool {
        func fail(_ code: String) {
            let failure = NappletBridgeFailure(code)
            page.send(["type":"wingman-napplet-result","version":3,"session":page.session,"requestId":request.id,"status":"error","code":failure.code,"message":failure.message])
        }
        // The gesture is checked before any await so a delayed or scripted request cannot borrow a later tap.
        if request.operation == "present" && !page.consumeGesture() { fail("gesture_required"); return true }
        busy = true
        let epoch = generation
        deadline = Task { [weak self] in
            try? await Task.sleep(for:.seconds(45)); guard !Task.isCancelled, let self else { return }
            task?.cancel(); busy = false; fail("unavailable")
        }
        task = Task { [weak self, weak page] in
            guard let self, let page else { return }
            do {
                try await authorize()
                let result: Data
                if request.operation == "present", let handle = request.handle {
                    try await present(handle)
                    result = try GenericJSON.canonical(["handle":handle,"presented":true] as [String:Any])
                } else {
                    result = try await bridge(request)
                    try await authorize()
                }
                guard !Task.isCancelled, !closed, generation == epoch, self.page === page else { return }
                page.sendRuntime(["type":"wingman-napplet-result","version":3,"session":page.session,"requestId":request.id,"status":"ready"],result:try GenericJSON.canonicalData(result))
            } catch {
                guard !Task.isCancelled, !closed, generation == epoch, self.page === page else { return }
                // A denied File is an ordinary result; only installation or context loss closes the document.
                if let known = error as? NappletBridgeFailure { fail(known.code) }
                else if CachedContentFailure.invalidates(error) { destroy("Access was revoked or the napplet is unavailable."); return }
                else { fail(NappletBridgeFailure.from(error).code) }
            }
            busy = false; deadline?.cancel()
        }
        return true
    }
}
