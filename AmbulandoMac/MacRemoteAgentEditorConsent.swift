import AmbulandoCore
import Foundation

/// Phase 3 (spec row 10), requester side: after this person assigns a Routine edition with a schedule and no inputs to an
/// enrolled machine, they sign a trigger consent for exactly that assignment with their own key. The assigned machine
/// then enables the approved schedule without a local enable. Consent is never an approval, an assignment or a proxy, and
/// it is optional: without storage 7, or if anything fails, the machine's local enable remains available.
enum MacRemoteAgentEditorConsent {
    @MainActor
    static func afterAssign(_ proposal: RoutineProposal, target: PersonalInboxTarget) async {
        guard target.isCurrent, let typed = target.typed, let ownerNpub = target.entry.workspace.ownerNpub,
              proposal.payload["triggers"]?.values?.contains(where: { $0["kind"]?.text == "schedule" }) == true,
              (try? RoutineTestInputs(payload: proposal.payload))?.names.isEmpty == true,
              let routine = proposal.payload["routine_id"]?.text else { return }
        let scope = target.boundary
        let identity = target.runtime.sync.identity
        let reader = target.store.reader
        do {
            let record = try await typed.routineExecution(proposal, assigning: false, validate: MacRoutineExecution.validator)
            guard record["workspace_device"] == .bool(true), let decision = record["decision"]?.text,
                  let binding = record["binding"]?["binding_id"]?.text else { return }
            let members = try await reader.members(workspaceId: scope.workspaceId)
            guard let owner = members.first(where: { $0.npub == ownerNpub })?.actorId,
                  let me = members.first(where: { $0.npub == scope.signerNpub })?.actorId else { return }
            let pins = try RoutineTriggerConsent.Pins(channelId: proposal.channel, routineId: routine, versionId: proposal.version,
                                                      decisionId: decision, bindingId: binding, payloadSha256: proposal.digest)
            let tables = try typed.remoteAgentEditorTables(ownerActorId: owner) {
                Set(try await reader.members(workspaceId: scope.workspaceId).map(\.actorId))
            }
            let signer = scope.signerNpub
            guard target.isCurrent else { return }
            try await tables.writeConsent(pins, ownerActorId: owner, selfActorId: me) { template in
                try await identity.requireSigner(npub: signer)
                return try await identity.sign(template)
            }
        } catch {
            // Optional: storage 7 not installed yet, offline or refused. The local enable on the machine still works.
        }
    }
}
