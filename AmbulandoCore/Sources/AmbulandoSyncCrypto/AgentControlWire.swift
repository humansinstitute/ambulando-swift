import Foundation

// MARK: - Wire DTOs for `/api/v5/agent-control` (contract `agent-control-plane-v1` §4)

/// A NIP-44 v2 wrapped key row (`agent_cp_keys`).
public struct AgentControlKeyWrap: Codable, Sendable, Equatable {
    public let recipientNpub: String?
    public let epoch: Int?
    public let wrapperNpub: String?
    public let wrappedKey: String

    enum CodingKeys: String, CodingKey {
        case recipientNpub = "recipient_npub"
        case epoch
        case wrapperNpub = "wrapper_npub"
        case wrappedKey = "wrapped_key"
    }

    public init(recipientNpub: String? = nil, epoch: Int? = nil, wrapperNpub: String? = nil, wrappedKey: String) {
        self.recipientNpub = recipientNpub
        self.epoch = epoch
        self.wrapperNpub = wrapperNpub
        self.wrappedKey = wrappedKey
    }
}

/// Wire row for `agent_cp_devices`. `metaEnc`/`metaSig` may be `null` with `stale: true` after rotation
/// until the surviving host republishes under `epoch + 1`.
public struct AgentControlDeviceRecord: Codable, Sendable, Equatable {
    public let deviceNpub: String
    public let metaEnc: AgentControlEnvelope?
    public let metaSig: AgentControlProofEvent?
    public let metaRev: Int64
    public let stale: Bool?
    public let revokedAt: String?
    public let createdAt: String?
    public let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case deviceNpub = "device_npub"
        case metaEnc = "meta_enc"
        case metaSig = "meta_sig"
        case metaRev = "meta_rev"
        case stale
        case revokedAt = "revoked_at"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(
        deviceNpub: String,
        metaEnc: AgentControlEnvelope?,
        metaSig: AgentControlProofEvent?,
        metaRev: Int64,
        stale: Bool? = nil,
        revokedAt: String? = nil,
        createdAt: String? = nil,
        updatedAt: String? = nil
    ) {
        self.deviceNpub = deviceNpub
        self.metaEnc = metaEnc
        self.metaSig = metaSig
        self.metaRev = metaRev
        self.stale = stale
        self.revokedAt = revokedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var isRevoked: Bool { revokedAt != nil }
    public var isStale: Bool { stale == true || metaEnc == nil || metaSig == nil }
}

/// Wire row for `agent_cp_agents` including Strengthened A rotation provenance fields.
public struct AgentControlAgentRecord: Codable, Sendable, Equatable {
    public let agentId: String
    public let deviceNpub: String
    public let agentNpub: String?
    public let state: AgentControlAgentState
    public let desiredEnc: AgentControlEnvelope
    public let desiredSig: AgentControlProofEvent
    public let desiredSignerNpub: String
    public let desiredResealedByNpub: String?
    public let desiredOriginSig: AgentControlProofEvent?
    public let desiredRev: Int64
    public let reportedEnc: AgentControlEnvelope?
    public let reportedSig: AgentControlProofEvent?
    public let reportedRev: Int64
    public let reportedStale: Bool?
    public let createdAt: String?
    public let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case agentId = "agent_id"
        case deviceNpub = "device_npub"
        case agentNpub = "agent_npub"
        case state
        case desiredEnc = "desired_enc"
        case desiredSig = "desired_sig"
        case desiredSignerNpub = "desired_signer_npub"
        case desiredResealedByNpub = "desired_resealed_by_npub"
        case desiredOriginSig = "desired_origin_sig"
        case desiredRev = "desired_rev"
        case reportedEnc = "reported_enc"
        case reportedSig = "reported_sig"
        case reportedRev = "reported_rev"
        case reportedStale = "reported_stale"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(
        agentId: String,
        deviceNpub: String,
        agentNpub: String? = nil,
        state: AgentControlAgentState,
        desiredEnc: AgentControlEnvelope,
        desiredSig: AgentControlProofEvent,
        desiredSignerNpub: String,
        desiredResealedByNpub: String? = nil,
        desiredOriginSig: AgentControlProofEvent? = nil,
        desiredRev: Int64,
        reportedEnc: AgentControlEnvelope? = nil,
        reportedSig: AgentControlProofEvent? = nil,
        reportedRev: Int64 = 0,
        reportedStale: Bool? = nil,
        createdAt: String? = nil,
        updatedAt: String? = nil
    ) {
        self.agentId = agentId
        self.deviceNpub = deviceNpub
        self.agentNpub = agentNpub
        self.state = state
        self.desiredEnc = desiredEnc
        self.desiredSig = desiredSig
        self.desiredSignerNpub = desiredSignerNpub
        self.desiredResealedByNpub = desiredResealedByNpub
        self.desiredOriginSig = desiredOriginSig
        self.desiredRev = desiredRev
        self.reportedEnc = reportedEnc
        self.reportedSig = reportedSig
        self.reportedRev = reportedRev
        self.reportedStale = reportedStale
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var isReportedStale: Bool { reportedStale == true || reportedEnc == nil || reportedSig == nil }
}

/// Wire snapshot returned by `GET /api/v5/agent-control`.
public struct AgentControlSnapshot: Codable, Sendable, Equatable {
    public let ownerNpub: String
    public let currentEpoch: Int
    public let policyRev: Int64
    public let delegationPolicy: AgentControlDelegationPolicy
    public let delegationPolicySig: AgentControlProofEvent?
    public let myKeyWrap: AgentControlKeyWrap?
    public let devices: [AgentControlDeviceRecord]
    public let agents: [AgentControlAgentRecord]
    public let cursor: String

    enum CodingKeys: String, CodingKey {
        case ownerNpub = "owner_npub"
        case currentEpoch = "current_epoch"
        case policyRev = "policy_rev"
        case delegationPolicy = "delegation_policy"
        case delegationPolicySig = "delegation_policy_sig"
        case myKeyWrap = "my_key_wrap"
        case devices
        case agents
        case cursor
    }

    public init(
        ownerNpub: String,
        currentEpoch: Int,
        policyRev: Int64,
        delegationPolicy: AgentControlDelegationPolicy,
        delegationPolicySig: AgentControlProofEvent?,
        myKeyWrap: AgentControlKeyWrap?,
        devices: [AgentControlDeviceRecord],
        agents: [AgentControlAgentRecord],
        cursor: String
    ) {
        self.ownerNpub = ownerNpub
        self.currentEpoch = currentEpoch
        self.policyRev = policyRev
        self.delegationPolicy = delegationPolicy
        self.delegationPolicySig = delegationPolicySig
        self.myKeyWrap = myKeyWrap
        self.devices = devices
        self.agents = agents
        self.cursor = cursor
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ownerNpub = try c.decode(String.self, forKey: .ownerNpub)
        currentEpoch = try c.decode(Int.self, forKey: .currentEpoch)
        policyRev = try c.decode(Int64.self, forKey: .policyRev)
        delegationPolicy = try c.decode(AgentControlDelegationPolicy.self, forKey: .delegationPolicy)
        delegationPolicySig = try c.decodeIfPresent(AgentControlProofEvent.self, forKey: .delegationPolicySig)
        myKeyWrap = try c.decodeIfPresent(AgentControlKeyWrap.self, forKey: .myKeyWrap)
        devices = try c.decodeIfPresent([AgentControlDeviceRecord].self, forKey: .devices) ?? []
        agents = try c.decodeIfPresent([AgentControlAgentRecord].self, forKey: .agents) ?? []
        if let intCursor = try? c.decode(Int64.self, forKey: .cursor) {
            cursor = String(intCursor)
        } else if let stringCursor = try? c.decode(String.self, forKey: .cursor) {
            cursor = stringCursor
        } else {
            cursor = "0"
        }
    }
}

public enum AgentControlStreamEventType: String, Codable, Sendable, Equatable {
    case policyUpdated = "policy_updated"
    case epochRotated = "epoch_rotated"
    case deviceUpdated = "device_updated"
    case agentDesired = "agent_desired"
    case agentReported = "agent_reported"
}

/// SSE `event` wake frame from `GET /api/v5/agent-control/stream` (§4.9).
/// Supports integer `cursor` (canonical contract) as well as legacy `seq` key.
public struct AgentControlStreamNotice: Sendable, Equatable {
    public let cursor: Int64
    public let eventType: AgentControlStreamEventType
    public let targetDeviceNpub: String?
    public let agentId: String?

    public init(
        cursor: Int64,
        eventType: AgentControlStreamEventType,
        targetDeviceNpub: String? = nil,
        agentId: String? = nil
    ) {
        self.cursor = cursor
        self.eventType = eventType
        self.targetDeviceNpub = targetDeviceNpub
        self.agentId = agentId
    }

    public static func parse(data: Data) throws -> AgentControlStreamNotice {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawType = obj["event_type"] as? String,
              let eventType = AgentControlStreamEventType(rawValue: rawType) else {
            throw AgentControlCryptoError.malformedEnvelope
        }
        let cursorVal = obj["cursor"] ?? obj["seq"]
        let cursor: Int64
        if let n = cursorVal as? NSNumber {
            cursor = n.int64Value
        } else if let s = cursorVal as? String, let parsed = Int64(s) {
            cursor = parsed
        } else {
            throw AgentControlCryptoError.malformedEnvelope
        }
        return AgentControlStreamNotice(
            cursor: cursor,
            eventType: eventType,
            targetDeviceNpub: obj["target_device_npub"] as? String,
            agentId: obj["agent_id"] as? String
        )
    }
}

public enum AgentControlStreamEvent: Sendable, Equatable {
    case ready(cursor: String?, sessionExpiresAt: String?)
    case event(AgentControlStreamNotice)
    case sessionExpired(cursor: String?)
    case terminalError(code: String)
}

// MARK: - Mutation Request Bodies

public struct AgentControlInitRequest: Codable, Sendable, Equatable {
    public let wrappedKey: String
    public let delegationPolicy: AgentControlDelegationPolicy
    public let delegationPolicySig: AgentControlProofEvent

    enum CodingKeys: String, CodingKey {
        case wrappedKey = "wrapped_key"
        case delegationPolicy = "delegation_policy"
        case delegationPolicySig = "delegation_policy_sig"
    }

    public init(
        wrappedKey: String,
        delegationPolicy: AgentControlDelegationPolicy,
        delegationPolicySig: AgentControlProofEvent
    ) {
        self.wrappedKey = wrappedKey
        self.delegationPolicy = delegationPolicy
        self.delegationPolicySig = delegationPolicySig
    }
}

public struct AgentControlUpsertDeviceRequest: Codable, Sendable, Equatable {
    public let expectedRev: Int64
    public let metaEnc: AgentControlEnvelope
    public let metaSig: AgentControlProofEvent
    public let wrappedKey: String?

    enum CodingKeys: String, CodingKey {
        case expectedRev = "expected_rev"
        case metaEnc = "meta_enc"
        case metaSig = "meta_sig"
        case wrappedKey = "wrapped_key"
    }

    public init(
        expectedRev: Int64,
        metaEnc: AgentControlEnvelope,
        metaSig: AgentControlProofEvent,
        wrappedKey: String? = nil
    ) {
        self.expectedRev = expectedRev
        self.metaEnc = metaEnc
        self.metaSig = metaSig
        self.wrappedKey = wrappedKey
    }
}

public struct AgentControlUpdatePolicyRequest: Codable, Sendable, Equatable {
    public let expectedPolicyRev: Int64
    public let delegationPolicy: AgentControlDelegationPolicy
    public let delegationPolicySig: AgentControlProofEvent
    public let keyWraps: [AgentControlKeyWrap]?

    enum CodingKeys: String, CodingKey {
        case expectedPolicyRev = "expected_policy_rev"
        case delegationPolicy = "delegation_policy"
        case delegationPolicySig = "delegation_policy_sig"
        case keyWraps = "key_wraps"
    }

    public init(
        expectedPolicyRev: Int64,
        delegationPolicy: AgentControlDelegationPolicy,
        delegationPolicySig: AgentControlProofEvent,
        keyWraps: [AgentControlKeyWrap]? = nil
    ) {
        self.expectedPolicyRev = expectedPolicyRev
        self.delegationPolicy = delegationPolicy
        self.delegationPolicySig = delegationPolicySig
        self.keyWraps = keyWraps
    }
}

public struct AgentControlRotateRequest: Codable, Sendable, Equatable {
    public struct ResealedAgent: Codable, Sendable, Equatable {
        public let agentId: String
        public let expectedDesiredRev: Int64
        public let desiredEnc: AgentControlEnvelope
        public let desiredSig: AgentControlProofEvent

        enum CodingKeys: String, CodingKey {
            case agentId = "agent_id"
            case expectedDesiredRev = "expected_desired_rev"
            case desiredEnc = "desired_enc"
            case desiredSig = "desired_sig"
        }

        public init(
            agentId: String,
            expectedDesiredRev: Int64,
            desiredEnc: AgentControlEnvelope,
            desiredSig: AgentControlProofEvent
        ) {
            self.agentId = agentId
            self.expectedDesiredRev = expectedDesiredRev
            self.desiredEnc = desiredEnc
            self.desiredSig = desiredSig
        }
    }

    public struct ResealedDevice: Codable, Sendable, Equatable {
        public let deviceNpub: String
        public let expectedMetaRev: Int64
        public let metaEnc: AgentControlEnvelope
        public let metaSig: AgentControlProofEvent

        enum CodingKeys: String, CodingKey {
            case deviceNpub = "device_npub"
            case expectedMetaRev = "expected_meta_rev"
            case metaEnc = "meta_enc"
            case metaSig = "meta_sig"
        }

        public init(
            deviceNpub: String,
            expectedMetaRev: Int64,
            metaEnc: AgentControlEnvelope,
            metaSig: AgentControlProofEvent
        ) {
            self.deviceNpub = deviceNpub
            self.expectedMetaRev = expectedMetaRev
            self.metaEnc = metaEnc
            self.metaSig = metaSig
        }
    }

    public let expectedEpoch: Int
    public let revokeDevices: [String]?
    public let delegationPolicy: AgentControlDelegationPolicy?
    public let delegationPolicySig: AgentControlProofEvent?
    public let expectedPolicyRev: Int64?
    public let keyWraps: [AgentControlKeyWrap]
    public let agents: [ResealedAgent]
    public let devices: [ResealedDevice]?

    enum CodingKeys: String, CodingKey {
        case expectedEpoch = "expected_epoch"
        case revokeDevices = "revoke_devices"
        case delegationPolicy = "delegation_policy"
        case delegationPolicySig = "delegation_policy_sig"
        case expectedPolicyRev = "expected_policy_rev"
        case keyWraps = "key_wraps"
        case agents
        case devices
    }

    public init(
        expectedEpoch: Int,
        revokeDevices: [String]? = nil,
        delegationPolicy: AgentControlDelegationPolicy? = nil,
        delegationPolicySig: AgentControlProofEvent? = nil,
        expectedPolicyRev: Int64? = nil,
        keyWraps: [AgentControlKeyWrap],
        agents: [ResealedAgent],
        devices: [ResealedDevice]? = nil
    ) {
        self.expectedEpoch = expectedEpoch
        self.revokeDevices = revokeDevices
        self.delegationPolicy = delegationPolicy
        self.delegationPolicySig = delegationPolicySig
        self.expectedPolicyRev = expectedPolicyRev
        self.keyWraps = keyWraps
        self.agents = agents
        self.devices = devices
    }
}

public struct AgentControlCreateAgentRequest: Codable, Sendable, Equatable {
    public let agentId: String
    public let deviceNpub: String
    public let agentNpub: String?
    public let state: AgentControlAgentState?
    public let desiredEnc: AgentControlEnvelope
    public let desiredSig: AgentControlProofEvent

    enum CodingKeys: String, CodingKey {
        case agentId = "agent_id"
        case deviceNpub = "device_npub"
        case agentNpub = "agent_npub"
        case state
        case desiredEnc = "desired_enc"
        case desiredSig = "desired_sig"
    }

    public init(
        agentId: String,
        deviceNpub: String,
        agentNpub: String? = nil,
        state: AgentControlAgentState? = nil,
        desiredEnc: AgentControlEnvelope,
        desiredSig: AgentControlProofEvent
    ) {
        self.agentId = agentId
        self.deviceNpub = deviceNpub
        self.agentNpub = agentNpub
        self.state = state
        self.desiredEnc = desiredEnc
        self.desiredSig = desiredSig
    }
}

public struct AgentControlPutDesiredRequest: Codable, Sendable, Equatable {
    public let expectedDesiredRev: Int64
    public let desiredEnc: AgentControlEnvelope
    public let desiredSig: AgentControlProofEvent
    public let state: AgentControlAgentState?

    enum CodingKeys: String, CodingKey {
        case expectedDesiredRev = "expected_desired_rev"
        case desiredEnc = "desired_enc"
        case desiredSig = "desired_sig"
        case state
    }

    public init(
        expectedDesiredRev: Int64,
        desiredEnc: AgentControlEnvelope,
        desiredSig: AgentControlProofEvent,
        state: AgentControlAgentState? = nil
    ) {
        self.expectedDesiredRev = expectedDesiredRev
        self.desiredEnc = desiredEnc
        self.desiredSig = desiredSig
        self.state = state
    }
}

public struct AgentControlPutReportedRequest: Codable, Sendable, Equatable {
    public let expectedReportedRev: Int64
    public let reportedEnc: AgentControlEnvelope
    public let reportedSig: AgentControlProofEvent
    public let agentNpub: String?
    public let state: AgentControlAgentState?

    enum CodingKeys: String, CodingKey {
        case expectedReportedRev = "expected_reported_rev"
        case reportedEnc = "reported_enc"
        case reportedSig = "reported_sig"
        case agentNpub = "agent_npub"
        case state
    }

    public init(
        expectedReportedRev: Int64,
        reportedEnc: AgentControlEnvelope,
        reportedSig: AgentControlProofEvent,
        agentNpub: String? = nil,
        state: AgentControlAgentState? = nil
    ) {
        self.expectedReportedRev = expectedReportedRev
        self.reportedEnc = reportedEnc
        self.reportedSig = reportedSig
        self.agentNpub = agentNpub
        self.state = state
    }
}

/// Decrypted snapshot view shared by owner/delegate clients and the headless host.
public struct AgentControlDecryptedDevice: Sendable, Equatable {
    public let record: AgentControlDeviceRecord
    public let metadata: AgentControlDeviceMetadata?
    public let metadataPlaintext: Data?
    public let verifiedSignerNpub: String?

    public init(
        record: AgentControlDeviceRecord,
        metadata: AgentControlDeviceMetadata?,
        metadataPlaintext: Data? = nil,
        verifiedSignerNpub: String?
    ) {
        self.record = record
        self.metadata = metadata
        self.metadataPlaintext = metadataPlaintext
        self.verifiedSignerNpub = verifiedSignerNpub
    }
}

public struct AgentControlDecryptedAgent: Sendable, Equatable {
    public let record: AgentControlAgentRecord
    public let desired: AgentControlDesiredPayload
    /// Exact decrypted UTF-8 plaintext bytes, preserved verbatim across rotation resealing.
    public let desiredPlaintext: Data
    public let verifiedDesiredSignerNpub: String
    public let desiredProofMode: AgentControlDesiredProofMode
    /// Original signer npub (preserved across repeated rotations).
    public let originSignerNpub: String
    /// Original unrotated desired event ID (preserved across repeated rotations).
    public let originEventId: String
    /// Effective state verified from signed proof tags (never trusts server stripping `pending_owner_approval`).
    public let effectiveState: AgentControlAgentState
    public let reported: AgentControlReportedPayload?
    public let verifiedReportedSignerNpub: String?

    public init(
        record: AgentControlAgentRecord,
        desired: AgentControlDesiredPayload,
        desiredPlaintext: Data,
        verifiedDesiredSignerNpub: String,
        desiredProofMode: AgentControlDesiredProofMode,
        originSignerNpub: String,
        originEventId: String,
        effectiveState: AgentControlAgentState,
        reported: AgentControlReportedPayload? = nil,
        verifiedReportedSignerNpub: String? = nil
    ) {
        self.record = record
        self.desired = desired
        self.desiredPlaintext = desiredPlaintext
        self.verifiedDesiredSignerNpub = verifiedDesiredSignerNpub
        self.desiredProofMode = desiredProofMode
        self.originSignerNpub = originSignerNpub
        self.originEventId = originEventId
        self.effectiveState = effectiveState
        self.reported = reported
        self.verifiedReportedSignerNpub = verifiedReportedSignerNpub
    }
}
