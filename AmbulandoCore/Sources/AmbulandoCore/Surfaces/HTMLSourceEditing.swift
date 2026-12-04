import Foundation
import Observation

/// The HTML source editor of one File. An unsaved recovery on this device is shown as soon as it is read, before any
/// remote history or source, and nothing loaded later replaces it: the head source never overwrites recovered text and
/// the recovery file is never removed until a save is accepted.
///
/// The recovery keeps its original base revision; Save checks that revision on the server. Save waits for the version
/// history, and the source is only ever shown as text (it is never rendered here).
@MainActor @Observable
public final class HTMLSourceEditing {
    public struct Loader: Sendable {
        public var history: @Sendable () async throws -> (currentVersionId: String?, versions: [BoardVersion])
        public var source: @Sendable (BoardVersion) async throws -> String
        public var save: @Sendable (_ base: String, _ source: String) async throws -> Void
        public init(history: @escaping @Sendable () async throws -> (currentVersionId: String?, versions: [BoardVersion]),
                    source: @escaping @Sendable (BoardVersion) async throws -> String,
                    save: @escaping @Sendable (_ base: String, _ source: String) async throws -> Void) {
            self.history = history; self.source = source; self.save = save
        }
    }

    public private(set) var versions: [BoardVersion] = []
    public private(set) var base = ""
    public private(set) var selected = ""
    public var source = "" { didSet { if source != oldValue { persist() } } }
    public private(set) var loadedSource = ""
    public private(set) var message: String?
    public private(set) var busy = false
    /// The source can be read and edited.
    public private(set) var ready = false
    /// Versions are known, so Save can check its base revision.
    public private(set) var historyLoaded = false
    /// The editor holds an unsaved draft from this device (recovered or reviewed), not a loaded revision.
    public private(set) var recoveredLocal = false
    public private(set) var historyFailed = false
    /// History loads in the background: a recovered source stays editable meanwhile.
    public private(set) var historyLoading = false
    public private(set) var legacyRecovery: HTMLSourceDraftStore.Draft?
    /// Reading this File's history was definitively refused (HTTP 401, 403 or 404). A recovery is withdrawn from the
    /// editor and cannot be saved; its file stays on this device, as it did before recoveries were shown early.
    public private(set) var denied = false

    @ObservationIgnored private let store: HTMLSourceDraftStore?
    @ObservationIgnored private let loader: Loader
    /// The editor's exact workspace boundary is still selected and readable.
    @ObservationIgnored private let current: @MainActor () -> Bool
    /// The recovery may be written (unlocked, same boundary).
    @ObservationIgnored private let canPersist: @MainActor () -> Bool

    public init(store: HTMLSourceDraftStore?, loader: Loader, current: @escaping @MainActor () -> Bool, canPersist: @escaping @MainActor () -> Bool) {
        self.store = store; self.loader = loader; self.current = current; self.canPersist = canPersist
    }

    public var dirty: Bool { recoveredLocal || source != loadedSource }
    public var canSave: Bool { ready && historyLoaded && !historyLoading && !busy && !base.isEmpty && !denied }

    /// A refusal that a retry will not change (unlike offline or 5xx, which keep the recovery with Retry).
    public static func isDenial(_ error: any Error) -> Bool {
        guard case TowerError.http(let status, _, _) = error else { return false }
        return [401, 403, 404].contains(status)
    }

    public func open() async {
        legacyRecovery = store?.legacyForReview()
        if let recovery = store?.load(), current() {
            base = recovery.base
            recoveredLocal = true
            source = recovery.source   // not ready yet: nothing is rewritten
            ready = true
            message = "Recovered your unsaved source from this device. Checking saved versions…"
        }
        await loadHistory()
    }

    /// Loads (or retries) the version list. A recovery stays in the editor whatever the outcome.
    public func loadHistory() async {
        guard !historyLoading, !denied else { return }
        historyLoading = true
        let history: (currentVersionId: String?, versions: [BoardVersion])
        do { history = try await loader.history() }
        catch {
            historyLoading = false
            guard current() else { return }
            if Self.isDenial(error) { withdraw(error); return }
            historyFailed = true; historyLoaded = false
            message = recoveredLocal
                ? "Saved versions are unavailable: \(error.localizedDescription) Your recovered source is kept on this device; Save is available once versions load."
                : error.localizedDescription
            return
        }
        historyLoading = false
        guard current() else { return }
        versions = history.versions; historyLoaded = true; historyFailed = false
        let head = history.currentVersionId ?? ""
        if recoveredLocal {
            selected = versions.contains(where: { $0.id == base }) ? base : head
            message = "Recovered your unsaved source. Save checks its original revision."
        } else {
            base = head; selected = head
            await read(head)
        }
    }

    /// Hides the editor's source and offers nothing to save. Nothing is written: the recovery file is kept.
    private func withdraw(_ error: any Error) {
        denied = true
        ready = false   // first, so clearing the text below cannot rewrite or remove the recovery file
        historyFailed = false; historyLoaded = false; versions = []
        source = ""; loadedSource = ""; legacyRecovery = nil
        message = "You no longer have access to this file: \(error.localizedDescription)"
            + (recoveredLocal ? " Your unsaved source stays on this device but is not shown or saved while access is refused." : "")
    }

    /// Browsing another revision loads its source. Unsaved text must be saved (or rebased) first.
    public func select(_ id: String) {
        guard id != selected, !dirty, !busy, historyLoaded else { return }
        selected = id
        Task { await read(id) }
    }

    private func read(_ id: String) async {
        guard let version = versions.first(where: { $0.id == id }), !recoveredLocal else { return }
        busy = true; ready = false
        defer { busy = false }
        do {
            let text = try await loader.source(version)
            guard current(), !recoveredLocal else { return }
            loadedSource = text; source = text; ready = true; message = nil
        } catch { message = error.localizedDescription }
    }

    /// Writes the recovery for this File (or removes it when the editor holds an unchanged loaded revision).
    public func persist() {
        guard ready, !denied, let store, canPersist() else { return }
        if !recoveredLocal && source == loadedSource { try? store.remove(); return }
        do { try store.save(.init(base: base, source: source)) }
        catch { message = "Could not keep a recovery draft: \(error.localizedDescription)" }
    }

    /// Loads the older boundary-less draft for explicit review. Its original file is kept.
    public func reviewLegacy() {
        guard ready, let recovery = legacyRecovery, current() else { return }
        base = recovery.base
        recoveredLocal = true
        legacyRecovery = nil
        source = recovery.source
        persist()
        message = "Older source loaded for review. Nothing is published until Save revision. The original recovery copy is kept."
    }

    /// Keeps the unsaved source but checks it against the latest revision on Save.
    public func rebase() async {
        guard canPersist(), !busy, !denied else { return }
        busy = true
        defer { busy = false }
        do {
            let history = try await loader.history()
            guard current(), let head = history.currentVersionId else { return }
            base = head; versions = history.versions; historyLoaded = true; historyFailed = false
            persist()
            message = "Your source is retained against the latest revision. Review it, then Save revision to publish."
        } catch {
            guard current() else { return }
            if Self.isDenial(error) { withdraw(error) } else { message = error.localizedDescription }
        }
    }

    /// Publishes a new revision from the recorded base. Returns true once accepted (the recovery is then removed).
    public func save() async -> Bool {
        guard canSave, canPersist() else { return false }
        busy = true
        defer { busy = false }
        do {
            try await loader.save(base, source)
            guard current() else { return false }
            try? store?.remove()
            recoveredLocal = false; ready = false
            return true
        } catch {
            persist()
            message = "Save failed; your source remains here. \(error.localizedDescription)"
            return false
        }
    }
}
