import Foundation

/// The existing durable write owns its retry identity. Native APIs without a wire mutation ID inherit this exact context.
public enum CoreNativeWriteContext {
    public struct Intent: Sendable {
        public let id: String
        public let origin: String
        public let signer: String
        public let workspace: String
        public let app: String
        init(_ item: WriteItem) { id = item.id; origin = item.origin; signer = item.signerNpub; workspace = item.workspaceId; app = item.appNpub }
        func matches(_ boundary: WorkspaceBoundary) -> Bool { origin == boundary.origin && signer == boundary.signerNpub && workspace == boundary.workspaceId && app == boundary.appNpub }
    }
    @TaskLocal public static var intent: Intent?
}
