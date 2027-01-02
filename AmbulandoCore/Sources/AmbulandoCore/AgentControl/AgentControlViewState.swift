import AmbulandoSyncCrypto
import Foundation

/// Derived pairing status for the local Mac host against the currently unlocked account and NStack control plane.
public enum MacPairingStatusKind: Equatable, Sendable {
    case unsupportedOrigin
    case helperUnavailable
    case notPaired
    case pairedAndSyncing, savedUnknown(running: Bool?), verifiedSyncUnknown
    case pairedSyncStopped
    case pairedRevokedOnServer
    case pairedNotFoundOnServer
    case pairedDifferentAccount(origin: String)

    public var actionTitle: String? {
        switch self {
        case .notPaired: "Pair this Mac"
        case .pairedSyncStopped: "Restart sync"
        case .pairedNotFoundOnServer: "Re-pair this Mac"
        default: nil
        }
    }

    public var statusLabel: String? {
        switch self {
        case .savedUnknown(let running):
            "Pairing saved locally · Local sync " + (running.map { $0 ? "running" : "stopped" } ?? "unknown") + " · Server status unavailable"
        case .verifiedSyncUnknown: "Paired to this account · Sync status unknown"
        case .pairedAndSyncing: "Paired to this account · Sync running"
        case .pairedSyncStopped: "Paired to this account · Sync stopped"
        case .pairedRevokedOnServer: "This Mac was revoked on the server"
        case .pairedNotFoundOnServer: "Pairing not confirmed on server"
        case .pairedDifferentAccount: "Paired to another account"
        case .unsupportedOrigin: "Pairing requires an HTTPS server"
        case .helperUnavailable: "Pairing status unavailable"
        case .notPaired: nil
        }
    }

    public static func canonicalHTTPSOrigin(_ raw: String?) -> String? {
        guard let raw,
              let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              let origin = try? TowerOrigin(raw).description else { return nil }
        return origin.hasSuffix("/") ? String(origin.dropLast()) : origin
    }

    public static func resolve(
        currentOrigin: String?,
        currentOwnerNpub: String?,
        localDeviceNpub: String?,
        helperConnected: Bool,
        savedOrigin: String?,
        savedOwnerNpub: String?,
        syncRunning: Bool?,
        snapshot: AgentControlDecryptedSnapshot?
    ) -> MacPairingStatusKind {
        guard let targetOrigin = canonicalHTTPSOrigin(currentOrigin),
              let owner = currentOwnerNpub, !owner.isEmpty else {
            return .unsupportedOrigin
        }
        guard helperConnected else { return .helperUnavailable }
        guard let savedOrigin, let savedOwnerNpub else { return .notPaired }
        let normalizedSaved = canonicalHTTPSOrigin(savedOrigin) ?? savedOrigin
        guard normalizedSaved == targetOrigin && savedOwnerNpub == owner else {
            return .pairedDifferentAccount(origin: savedOrigin)
        }
        let unavailable = Self.savedUnknown(running: syncRunning)
        guard let snapshot, snapshot.ownerNpub == owner, let localDeviceNpub, !localDeviceNpub.isEmpty,
              !snapshot.verificationFailures.contains(where: {
                  $0.slot == .device && $0.subjectId == localDeviceNpub
              }) else { return unavailable }
        let matches = snapshot.devices.filter { $0.record.deviceNpub == localDeviceNpub }
        guard let device = matches.first else { return .pairedNotFoundOnServer }
        guard matches.count == 1 else { return unavailable }
        if device.record.isRevoked { return .pairedRevokedOnServer }
        guard !device.record.isStale, device.metadata != nil, device.verifiedSignerNpub != nil else {
            return unavailable
        }
        guard let syncRunning else { return .verifiedSyncUnknown }
        return syncRunning == false ? .pairedSyncStopped : .pairedAndSyncing
    }
}

/// Pure filtering, sorting, status, and legacy-gating rules shared by the Mac Agents UI and unit tests.
public enum AgentControlViewRules {
    /// Active (non-revoked) devices, placing this Mac first when matched.
    public static func activeDevices(
        in snapshot: AgentControlDecryptedSnapshot,
        localDeviceNpub: String? = nil
    ) -> [AgentControlDecryptedDevice] {
        snapshot.devices
            .filter { !$0.record.isRevoked }
            .sorted { lhs, rhs in
                let lhsLocal = localDeviceNpub != nil && lhs.record.deviceNpub == localDeviceNpub
                let rhsLocal = localDeviceNpub != nil && rhs.record.deviceNpub == localDeviceNpub
                if lhsLocal != rhsLocal { return lhsLocal }
                let lhsName = (lhs.metadata?.name ?? lhs.record.deviceNpub).lowercased()
                let rhsName = (rhs.metadata?.name ?? rhs.record.deviceNpub).lowercased()
                if lhsName != rhsName { return lhsName < rhsName }
                return lhs.record.deviceNpub < rhs.record.deviceNpub
            }
    }

    static func replacesLegacy(state: AgentControlAgentState, device: String, activeDevices: Set<String>) -> Bool {
        state != .removed && activeDevices.contains(device)
    }

    /// Only agents on visible devices can replace a legacy row.
    public static func activeAgentKeys(in snapshot: AgentControlDecryptedSnapshot) -> Set<String> {
        var keys = Set<String>()
        let active = Set(activeDevices(in: snapshot).map { $0.record.deviceNpub })
        for agent in snapshot.agents where replacesLegacy(state: agent.effectiveState, device: agent.record.deviceNpub, activeDevices: active) {
            if let npub = agent.reported?.agentNpub,
               let hex = NostrKeys.publicKeyHex(npub: npub) {
                keys.insert(hex.lowercased())
            }
        }
        return keys
    }

    /// Non-removed agents on `deviceNpub` matching the active sidebar filter and search query.
    public static func visibleAgents(
        in snapshot: AgentControlDecryptedSnapshot,
        deviceNpub: String,
        filter: AgentFilter,
        query: String,
        localDeviceNpub: String?,
        currentWorkspaceId: String?,
        memberKeys: Set<String>
    ) -> [AgentControlDecryptedAgent] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceName = snapshot.devices.first(where: { $0.record.deviceNpub == deviceNpub })?.metadata?.name
        return snapshot.agents
            .filter { $0.record.deviceNpub == deviceNpub && $0.effectiveState != .removed }
            .filter { agent in
                switch filter {
                case .all, .mine:
                    return true
                case .thisDevice:
                    return localDeviceNpub != nil && agent.record.deviceNpub == localDeviceNpub
                case .workspace:
                    if let wsId = currentWorkspaceId?.lowercased(),
                       agent.desired.workspaces.contains(where: { $0.workspaceId.lowercased() == wsId }) {
                        return true
                    }
                    if let npub = agent.reported?.agentNpub,
                       let hex = NostrKeys.publicKeyHex(npub: npub)?.lowercased(),
                       memberKeys.contains(hex) {
                        return true
                    }
                    return false
                }
            }
            .filter { agent in
                guard !trimmed.isEmpty else { return true }
                let fields: [String?] = [
                    agent.desired.name,
                    agent.desired.displayName,
                    agent.desired.about,
                    agent.reported?.agentNpub,
                    deviceName,
                ]
                return fields.compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(trimmed) }
            }
            .sorted { ($0.desired.name.lowercased(), $0.record.agentId) < ($1.desired.name.lowercased(), $1.record.agentId) }
    }

    public static func deviceStatusLabel(_ device: AgentControlDecryptedDevice) -> String {
        if device.record.isStale { return "Awaiting host refresh" }
        if device.metadata?.online == true { return "Online" }
        return "Offline"
    }

    public static func agentStatusLabel(_ agent: AgentControlDecryptedAgent) -> String {
        let base: String
        if agent.effectiveState == .pendingOwnerApproval {
            base = "Pending owner approval"
        } else if agent.record.isReportedStale {
            base = "Awaiting host status"
        } else if agent.reported?.pendingReason == "workspace_membership_required" {
            base = "Membership pending"
        } else if let state = agent.reported?.connectionState, !state.isEmpty {
            base = state.replacingOccurrences(of: "_", with: " ").capitalized
        } else {
            base = "Provisioning"
        }
        var parts = [base]
        if let model = agent.reported?.activeModelId, !model.isEmpty {
            parts.append(model)
        } else if let model = agent.desired.modelId, !model.isEmpty {
            parts.append(model)
        }
        if let reported = agent.reported, reported.appliedDesiredRev < agent.record.desiredRev {
            parts.append("syncing rev \(agent.record.desiredRev)")
        }
        return parts.joined(separator: " · ")
    }
}
