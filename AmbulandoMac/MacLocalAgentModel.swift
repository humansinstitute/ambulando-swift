import AmbulandoCore
import Foundation

extension AppModel {
    /// Adds the Mac host agent's public key to the selected workspace; the human owner signs, the agent holds no human key.
    func addLocalAgentMember(agentNpub: String) async throws -> LocalAgentWorkspaceTarget {
        guard let sync, let connection, let workspace = selectedWorkspace, isUnlocked else { throw IdentityError.locked }
        return try await sync.addLocalAgentMember(connection, workspace, agentNpub: agentNpub)
    }
}
