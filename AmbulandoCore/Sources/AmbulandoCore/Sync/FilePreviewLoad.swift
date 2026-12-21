import Foundation
import Observation

/// One visible file preview. A retained screen must forget its revision on dismissal
/// so the first local read on return can retry even when the record hasn't changed.
@MainActor @Observable
public final class FilePreviewLoad {
    @ObservationIgnored private var file: FileRecord?
    private(set) var task: Task<Void, Never>?
    public var loading: Bool { task != nil }
    public private(set) var url: URL?
    public private(set) var error: String?

    public init() {}

    public func reset() {
        task?.cancel()
        task = nil
        file = nil
        url = nil
        error = nil
    }

    public func select(_ next: FileRecord?) -> Bool {
        guard file?.workspaceId != next?.workspaceId || file?.id != next?.id ||
                file?.rowVersion != next?.rowVersion || file?.storageObjectId != next?.storageObjectId ||
                file?.sha256 != next?.sha256 else { return false }
        reset()
        file = next
        return true
    }

    public func fetch(_ load: @escaping @MainActor (FileRecord) async throws -> URL) {
        guard let file, task == nil else { return }
        error = nil
        task = Task {
            // Only the active request may clear its spinner or publish a result.
            defer { if !Task.isCancelled { task = nil } }
            guard !Task.isCancelled else { return }
            let operation = Task { try await load(file) }
            let deadline = Task { try? await Task.sleep(for: .seconds(120)); if !Task.isCancelled { operation.cancel() } }
            defer { deadline.cancel() }
            do {
                let result = try await withTaskCancellationHandler { try await operation.value } onCancel: { operation.cancel() }
                try Task.checkCancellation()
                url = result
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }
}
