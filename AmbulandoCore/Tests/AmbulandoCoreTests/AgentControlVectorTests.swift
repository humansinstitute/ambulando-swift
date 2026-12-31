import Foundation
import P256K
import Testing
@testable import AmbulandoCore
@testable import AmbulandoSyncCrypto

/// Independently verifies every synthetic vector in NStack's shared fixture
/// `docs/contract/agent-control-plane-v1.vectors.json` byte-for-byte in Swift,
/// plus negative/tampering/validation/escalation cases.
@Suite struct AgentControlVectorTests {
    private static func loadVectors() throws -> [String: Any] {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let path = here.appendingPathComponent("Fixtures/agent-control-plane-v1.vectors.json")
        let data = try Data(contentsOf: path)
        let json = try JSONSerialization.jsonObject(with: data)
        return try #require(json as? [String: Any])
    }

    private static func decodeHex(_ hex: String) throws -> Data {
        try #require(Data(hex: hex))
    }

    @Test func nstackSharedVectorsMatchByteForByte() throws {
        let root = try Self.loadVectors()
        let identities = try #require(root["identities"] as? [String: [String: String]])
        var secretByNpub: [String: Data] = [:]

        // 1. Verify all 6 synthetic identities (secret -> pubkey -> npub).
        for (_, entry) in identities {
            let secret = try Self.decodeHex(try #require(entry["secret_key_hex"]))
            let expectedPub = try #require(entry["pubkey_hex"])
            let expectedNpub = try #require(entry["npub"])
            let priv = try P256K.Schnorr.PrivateKey(dataRepresentation: secret)
            let actualPub = Data(priv.xonly.bytes).hex
            #expect(actualPub == expectedPub)
            #expect(AgentControlBech32.npub(publicKeyHex: actualPub) == expectedNpub)
            #expect(AgentControlBech32.publicKeyHex(npub: expectedNpub) == expectedPub)
            secretByNpub[expectedNpub] = secret
        }

        let ownerNpub = try #require(identities["owner"]?["npub"])
        let keysObj = try #require(root["keys"] as? [String: String])
        let epochKeys: [Int: Data] = [
            1: try Self.decodeHex(try #require(keysObj["epoch_1_hex"])),
            2: try Self.decodeHex(try #require(keysObj["epoch_2_hex"])),
            3: try Self.decodeHex(try #require(keysObj["epoch_3_hex"])),
        ]

        // 2. Verify all NIP-44 v2 key wraps across epochs 1, 2, 3 (deterministic wrap + unwrap).
        let keyWraps = try #require(root["key_wraps"] as? [String: [[String: Any]]])
        for (_, entries) in keyWraps {
            for item in entries {
                let wrapperNpub = try #require(item["wrapper_npub"] as? String)
                let recipientNpub = try #require(item["recipient_npub"] as? String)
                let epoch = try #require((item["epoch"] as? NSNumber)?.intValue)
                let expectedPlain = try #require(item["plaintext_utf8"] as? String)
                let nonce = try Self.decodeHex(try #require(item["nip44_nonce_hex"] as? String))
                let expectedWrapped = try #require(item["wrapped_key"] as? String)
                let key = try #require(epochKeys[epoch])
                let wrapperSecret = try #require(secretByNpub[wrapperNpub])
                let recipientSecret = try #require(secretByNpub[recipientNpub])

                let actualPlain = try AgentControlCrypto.wrapKeyPlaintext(ownerNpub: ownerNpub, epoch: epoch, key: key)
                #expect(actualPlain == expectedPlain)

                let actualWrapped = try AgentControlCrypto.wrapKey(
                    key: key,
                    ownerNpub: ownerNpub,
                    epoch: epoch,
                    recipientNpub: recipientNpub,
                    wrapperSecret: wrapperSecret,
                    nonce: nonce
                )
                #expect(actualWrapped == expectedWrapped)

                let unwrapped = try AgentControlCrypto.unwrapKey(
                    expectedWrapped,
                    ownerNpub: ownerNpub,
                    epoch: epoch,
                    wrapperNpub: wrapperNpub,
                    recipientSecret: recipientSecret
                )
                #expect(unwrapped == key)
            }
        }

        // 3. Verify all canonical delegation policies (exact JSON order, non-alphabetical scopes, SHA-256, kind 33362 sig).
        let policies = try #require(root["policies"] as? [String: [String: Any]])
        for (name, item) in policies {
            let policyData = try JSONSerialization.data(withJSONObject: try #require(item["policy"]))
            let policy = try JSONDecoder().decode(AgentControlDelegationPolicy.self, from: policyData)
            let expectedCanonical = try #require(item["canonical_policy_json"] as? String)
            let expectedSha = try #require(item["policy_sha256"] as? String)
            let expectedContent = try #require(item["signed_content"] as? String)

            #expect(try policy.canonicalJSON() == expectedCanonical, "canonical JSON mismatch for \(name)")
            #expect(try policy.sha256Hex() == expectedSha, "sha256 mismatch for \(name)")
            #expect(try policy.signedContent() == expectedContent, "signed content mismatch for \(name)")

            let sigData = try JSONSerialization.data(withJSONObject: try #require(item["sig_event"]))
            let sigEvent = try JSONDecoder().decode(AgentControlProofEvent.self, from: sigData)
            try AgentControlCrypto.verifyPolicyProof(sigEvent, policy: policy, expectedOwnerNpub: ownerNpub)

            // Recompute event ID and confirm exact match.
            let recomputedId = AgentControlCrypto.eventId(
                pubkey: sigEvent.pubkey,
                createdAt: sigEvent.created_at,
                kind: sigEvent.kind,
                tags: policy.proofTags(),
                content: try policy.signedContent()
            )
            #expect(recomputedId == sigEvent.id, "policy event id mismatch for \(name)")
        }

        // 4. Verify all encrypted slot vectors (AAD, deterministic AES-256-GCM seal/open, envelope digest, kind 33362 proof).
        let slots = try #require(root["slots"] as? [String: [String: Any]])
        #expect(slots.count == 9)
        for (name, item) in slots {
            let slotStr = try #require(item["slot"] as? String)
            let slot = try #require(AgentControlSlot(rawValue: slotStr))
            let epoch = try #require((item["epoch"] as? NSNumber)?.intValue)
            let subjectId = try #require(item["subject_id"] as? String)
            let rev = try #require((item["rev"] as? NSNumber)?.int64Value)
            let deviceNpub = item["device_npub"] as? String
            let stateStr = item["state"] as? String
            let signerNpub = try #require(item["signer_npub"] as? String)
            let expectedAAD = try #require(item["aad_utf8"] as? String)
            let expectedAADHex = try #require(item["aad_hex"] as? String)
            let plaintext = try #require(item["plaintext_utf8"] as? String)
            let nonce = try Self.decodeHex(try #require(item["nonce_hex"] as? String))
            let expectedCanonEnv = try #require(item["canonical_envelope_json"] as? String)
            let expectedEnvSha = try #require(item["envelope_sha256"] as? String)
            let expectedSignedContent = try #require(item["signed_content"] as? String)
            let envData = try JSONSerialization.data(withJSONObject: try #require(item["envelope"]))
            let expectedEnv = try JSONDecoder().decode(AgentControlEnvelope.self, from: envData)
            let sigData = try JSONSerialization.data(withJSONObject: try #require(item["sig_event"]))
            let sigEvent = try JSONDecoder().decode(AgentControlProofEvent.self, from: sigData)
            let key = try #require(epochKeys[epoch])

            let aad = try AgentControlAAD(ownerNpub: ownerNpub, epoch: epoch, slot: slot, subjectId: subjectId, rev: rev)
            #expect(aad.aadString == expectedAAD, "AAD mismatch for \(name)")
            #expect(aad.aadData.hex == expectedAADHex, "AAD hex mismatch for \(name)")

            let sealed = try AgentControlCrypto.seal(Data(plaintext.utf8), key: key, aad: aad, nonce: nonce)
            #expect(sealed == expectedEnv, "sealed envelope mismatch for \(name)")
            #expect(sealed.canonicalJSON == expectedCanonEnv, "canonical envelope JSON mismatch for \(name)")
            #expect(sealed.sha256Hex == expectedEnvSha, "envelope sha256 mismatch for \(name)")
            #expect(sealed.signedContent == expectedSignedContent, "signed content mismatch for \(name)")

            let opened = try AgentControlCrypto.open(expectedEnv, key: key, aad: aad)
            #expect(String(decoding: opened, as: UTF8.self) == plaintext, "decrypted plaintext mismatch for \(name)")

            // Determine exact expected desiredMode when slot == .desired.
            var expectedMode: AgentControlDesiredProofMode? = nil
            if slot == .desired {
                if let modeDict = item["desired_mode"] as? [String: Any], let kind = modeDict["kind"] as? String {
                    switch kind {
                    case "reseal":
                        let rawState = try #require(modeDict["state"] as? String)
                        let rState = try #require(AgentControlAgentState(rawValue: rawState))
                        let oSigner = try #require(modeDict["originSignerNpub"] as? String)
                        let oId = try #require(modeDict["originId"] as? String)
                        expectedMode = .reseal(state: rState, originSignerNpub: oSigner, originId: oId)
                    case "approve":
                        expectedMode = .approve(proposalId: try #require(modeDict["proposalId"] as? String))
                    default:
                        expectedMode = .standard(state: stateStr.flatMap(AgentControlAgentState.init(rawValue:)))
                    }
                } else {
                    expectedMode = .standard(state: stateStr.flatMap(AgentControlAgentState.init(rawValue:)))
                }
                let parsedMode = try AgentControlCrypto.parseDesiredProofMode(from: sigEvent)
                if case .standard(let s) = expectedMode, s != .removed {
                    #expect(parsedMode == .standard(state: nil), "parsed mode mismatch for \(name)")
                } else {
                    #expect(parsedMode == expectedMode, "parsed mode mismatch for \(name)")
                }
            }

            let verifiedSigner = try AgentControlCrypto.verifySlotProof(
                sigEvent,
                envelope: expectedEnv,
                ownerNpub: ownerNpub,
                slot: slot,
                subjectId: subjectId,
                epoch: epoch,
                rev: rev,
                deviceNpub: deviceNpub,
                desiredMode: expectedMode,
                expectedSignerNpub: signerNpub
            )
            #expect(verifiedSigner == signerNpub, "verified signer mismatch for \(name)")

            // Validate desired payload schema rules on every desired vector.
            if slot == .desired {
                let desiredPayload = try JSONDecoder().decode(AgentControlDesiredPayload.self, from: opened)
                try AgentControlValidation.validateDesired(desiredPayload, expectedAgentId: subjectId)
            }
        }
    }

    @Test func rejectsTamperedCiphertextAADTagsAndPolicyViolations() throws {
        let ownerSecret = Data(repeating: 0x11, count: 32)
        let deviceSecret = Data(repeating: 0x22, count: 32)
        let delSecret = Data(repeating: 0x44, count: 32)
        let ownerNpub = AgentControlBech32.npub(publicKeyHex: Data(try P256K.Schnorr.PrivateKey(dataRepresentation: ownerSecret).xonly.bytes).hex)!
        let deviceNpub = AgentControlBech32.npub(publicKeyHex: Data(try P256K.Schnorr.PrivateKey(dataRepresentation: deviceSecret).xonly.bytes).hex)!
        let delNpub = AgentControlBech32.npub(publicKeyHex: Data(try P256K.Schnorr.PrivateKey(dataRepresentation: delSecret).xonly.bytes).hex)!
        let key = SyncCipher.randomKey()
        let agentId = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"

        // 1. Oversized ciphertext (>256 KiB) rejected.
        let aad = try AgentControlAAD(ownerNpub: ownerNpub, epoch: 1, slot: .desired, subjectId: agentId, rev: 1)
        #expect(throws: AgentControlCryptoError.envelopeTooLarge) {
            try AgentControlCrypto.seal(Data(repeating: 0x41, count: 256 * 1024), key: key, aad: aad)
        }

        // 2. Wrong AAD slot/rev/epoch fails authentication.
        let env = try AgentControlCrypto.seal(Data(#"{"v":1}"#.utf8), key: key, aad: aad)
        let wrongRev = try AgentControlAAD(ownerNpub: ownerNpub, epoch: 1, slot: .desired, subjectId: agentId, rev: 2)
        let wrongSlot = try AgentControlAAD(ownerNpub: ownerNpub, epoch: 1, slot: .reported, subjectId: agentId, rev: 1)
        #expect(throws: AgentControlCryptoError.authenticationFailed) {
            try AgentControlCrypto.open(env, key: key, aad: wrongRev)
        }
        #expect(throws: AgentControlCryptoError.authenticationFailed) {
            try AgentControlCrypto.open(env, key: key, aad: wrongSlot)
        }

        // 3. Policy canonicalization enforces non-alphabetical scope order and rejects wildcard + device, duplicates, bad timestamps.
        let reordered = AgentControlDelegationPolicy(ownerNpub: ownerNpub, policyRev: 2, delegates: [
            AgentControlDelegateRule(npub: delNpub, scopes: [.createAgent, .read, .configure], allowedDevices: ["*"]),
        ])
        let canonical = try reordered.canonicalJSON()
        #expect(canonical.contains(#""scopes":["read","configure","create_agent"]"#))

        let badWildcard = AgentControlDelegationPolicy(ownerNpub: ownerNpub, policyRev: 2, delegates: [
            AgentControlDelegateRule(npub: delNpub, scopes: [.read], allowedDevices: ["*", deviceNpub]),
        ])
        #expect(throws: AgentControlCryptoError.self) { try badWildcard.normalized() }

        let badExpiry = AgentControlDelegationPolicy(ownerNpub: ownerNpub, policyRev: 2, delegates: [
            AgentControlDelegateRule(npub: delNpub, scopes: [.read], allowedDevices: ["*"], expiresAt: "2027-06-30T12:00:00.000Z"),
        ])
        #expect(throws: AgentControlCryptoError.self) { try badExpiry.normalized() }

        // 4. Tag tampering / duplicate tags / reordered tags rejected.
        let originSig = try AgentControlCrypto.signSlotProof(
            envelope: env,
            ownerNpub: ownerNpub,
            slot: .desired,
            subjectId: agentId,
            rev: 1,
            deviceNpub: deviceNpub,
            secretScalar: delSecret
        )
        let badTags = originSig.tags + [["purpose", "approve"]]
        let tamperedEvent = try AgentControlCrypto.signProof(tags: badTags, content: env.signedContent, secretScalar: ownerSecret)
        #expect(throws: AgentControlCryptoError.self) {
            try AgentControlCrypto.parseDesiredProofMode(from: tamperedEvent)
        }
    }

    @Test func validationAndExpandsAccessRules() throws {
        let agentId = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let wsId = "6f1f7c2e-3b4a-4c5d-8e9f-0a1b2c3d4e5f"
        let ws2Id = "11111111-2222-4333-8444-555555555555"
        let ownerNpub = "npub1fu64hh9hes90w2808n8tjc2ajp5yhddjef0ctx4s7zmsgp6cwx4qgy4eg9"
        let otherNpub = "npub19s9he72nyjs86pfe3vjqzaxups47g3xedv2e4fk877c7v6rgpxgseu6h2f"
        let appA = "npub1gekhljh9v0jukzdq6xrshdvqx3yqgctc0xs5jjw0yg597xaw8uns47vduw"
        let appB = "npub183e2mk60muy6l98se9xhl6f28p48uux03gwctytrs6aj2dw8kxcsw0rcm2"

        #expect(AgentControlValidation.canonicalFolderPath("/Users/mini//code/") == "/Users/mini/code")
        #expect(AgentControlValidation.canonicalFolderPath("/Users/mini/../etc") == nil)
        #expect(AgentControlValidation.canonicalFolderPath("relative/path") == nil)
        #expect(AgentControlValidation.canonicalFolderPath("/Users/mini/./a") == nil)

        let base = AgentControlDesiredPayload(
            agentId: agentId,
            name: "Grug",
            instructions: "Stay simple.",
            workingFolder: "/Users/mini/.ambulando/grug",
            hostFolders: [
                .init(path: "/Users/mini/.ambulando/grug", mode: "read_write"),
                .init(path: "/Users/mini/code", mode: "read_only"),
            ],
            internetMode: "24h",
            workspaces: [
                .init(origin: "https://nstack.example.test", workspaceId: wsId, trustedAuthors: [ownerNpub], allowUnmentionedDM: false, allowedApps: [appA]),
            ]
        )
        try AgentControlValidation.validateDesired(base, expectedAgentId: agentId)

        // Credential leak rejected.
        var leak = base
        leak.instructions = "use sk-or-v1-abcdefghijklmnopqrstuvwxyz123456"
        #expect(throws: AgentControlValidationError.credentialLeakDetected) {
            try AgentControlValidation.validateDesired(leak, expectedAgentId: agentId)
        }

        // Non-escalating edits (instructions, narrowing internet, removing folder, reordering) -> false.
        var narrowed = base
        narrowed.instructions = "Even simpler."
        narrowed.internetMode = "off"
        narrowed.hostFolders = [.init(path: "/Users/mini/.ambulando/grug/", mode: "read_write")]
        #expect(!AgentControlValidation.expandsAccess(applied: base, next: narrowed))

        // Escalations -> true:
        // (a) internet 24h -> 7d
        var widerNet = base; widerNet.internetMode = "7d"
        #expect(AgentControlValidation.expandsAccess(applied: base, next: widerNet))
        // (b) read_only -> read_write
        var widerFolderMode = base; widerFolderMode.hostFolders[1].mode = "read_write"
        #expect(AgentControlValidation.expandsAccess(applied: base, next: widerFolderMode))
        // (c) subfolder is new folder (no prefix coverage)
        var subfolder = base; subfolder.hostFolders.append(.init(path: "/Users/mini/code/sub", mode: "read_only"))
        #expect(AgentControlValidation.expandsAccess(applied: base, next: subfolder))
        // (d) new trusted author
        var widerAuthor = base; widerAuthor.workspaces[0].trustedAuthors.append(otherNpub)
        #expect(AgentControlValidation.expandsAccess(applied: base, next: widerAuthor))
        // (e) allow_unmentioned_dm false -> true
        var widerDM = base; widerDM.workspaces[0].allowUnmentionedDM = true
        #expect(AgentControlValidation.expandsAccess(applied: base, next: widerDM))
        // (f) allowed_apps [appA] -> [appA, appB] or ["*"]
        var widerApps = base; widerApps.workspaces[0].allowedApps = [appA, appB]
        #expect(AgentControlValidation.expandsAccess(applied: base, next: widerApps))
        var wildcardApps = base; wildcardApps.workspaces[0].allowedApps = ["*"]
        #expect(AgentControlValidation.expandsAccess(applied: base, next: wildcardApps))
        // (g) new workspace
        var newWs = base; newWs.workspaces.append(.init(origin: "https://nstack.example.test", workspaceId: ws2Id, trustedAuthors: [ownerNpub], allowedApps: ["*"]))
        #expect(AgentControlValidation.expandsAccess(applied: base, next: newWs))
    }
}
