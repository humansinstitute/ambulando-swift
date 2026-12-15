import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// Trusted helper state only. A connection is admitted by the transport before
/// dispatch. Rotate the epoch on lock, sleep, disconnect or process replacement.
/// No epoch is admissible until reconciliation. Never decode this from IPC.
struct InstallationSession: Equatable {
    enum Peer { case desktop, worker, fx }
    let connection: UUID
    let epoch: UUID
    let peer: Peer
}

protocol InstallationCustody {
    func createPublicPoint(recheck: () throws -> Void) throws -> Data
    func signature(for challenge: InstallationChallenge, matching point: Data, recheck: () throws -> Void) throws -> Data
}

/// One helper-owned attempt. Only a test composition root exists. No listener,
/// caller-supplied signing bytes, authority provider or key handles on the wire.
final class RoutineInstallation<Store: InstallationCustody> {
    private let store: Store
    private let expected: InstallationSession
    private let authenticated: () throws -> InstallationSession?
    private let lock = NSLock()
    private var spent = false
    private typealias Failure = RoutineAuthentication.Failure

    private init(store: Store, expected: InstallationSession,
                 authenticated: @escaping () throws -> InstallationSession?) {
        self.store = store
        self.expected = expected
        self.authenticated = authenticated
    }

    #if DEBUG
    static func offline(store: Store, expected: InstallationSession,
                        authenticated: @escaping () throws -> InstallationSession?) -> RoutineInstallation {
        .init(store: store, expected: expected, authenticated: authenticated)
    }
    #endif

    private func check() throws {
        try Task.checkCancellation()
        guard expected.peer == .desktop, try authenticated() == expected else { throw Failure.denied }
        try Task.checkCancellation()
    }

    private func begin() throws {
        guard lock.withLock({
            defer { spent = true }
            return !spent
        }) else { throw Failure.denied }
        try check()
    }

    /// Separate local setup approval bound to this session and a single
    /// pending creation. A failed return can leave an unbound key. Never retry.
    func setup(approved: () throws -> InstallationSession?) throws -> Data {
        try begin()
        guard try approved() == expected else { throw Failure.denied }
        try check()
        let point = try store.createPublicPoint {
            guard try approved() == expected else { throw Failure.denied }
            try check()
        }
        guard point.count == 65, point.first == 4,
              try P256.Signing.PublicKey(x963Representation: point).x963Representation == point,
              try approved() == expected else { throw Failure.denied }
        try check()
        return point
    }

    private struct Prover: InstallationProver {
        let helper: RoutineInstallation
        let point: Data
        func prove(_ challenge: InstallationChallenge, recheck: () throws -> Void) throws -> Data {
            try helper.check()
            return try helper.store.signature(for: challenge, matching: point) {
                try recheck()
                try helper.check()
            }
        }
    }

    func authorize(_ request: RoutineConsent, using attempt: RoutineAuthentication,
                   consent: () throws -> RoutineConsent?, head: () throws -> RoutineAuthority.Head,
                   executor: (NostrEventTemplate) throws -> NostrEvent,
                   now: () -> Int64) throws -> RoutineAuthorization {
        try begin()
        guard let point = Data(hexString: request.scope.installation) else { throw Failure.denied }
        let result = try attempt.authorize(
            request.operation, occurrence: request.occurrence, requested: request.scope,
            installation: Prover(helper: self, point: point),
            executor: { try check(); return try executor($0) },
            consent: { try check(); return try consent() },
            currentHead: { try check(); return try head() }, now: now)
        try check()
        return result
    }
}

/// Intentionally file-private and never instantiated. The eventual signed
/// helper must supply its dedicated entitlement group from trusted build data.
private struct EnclaveCustody: InstallationCustody {
    let accessGroup: String
    private typealias Failure = RoutineAuthentication.Failure
    private let tag = Data("studio.otherstuff.ambulando.routines.installation.v2".utf8)

    private func lookup() throws -> SecKey? {
        guard !accessGroup.isEmpty, accessGroup != "*" else { throw Failure.denied }
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [CFString: Any] = [
            kSecClass: kSecClassKey, kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrApplicationTag: tag, kSecAttrAccessGroup: accessGroup,
            kSecUseDataProtectionKeychain: true, kSecAttrSynchronizable: false,
            kSecUseAuthenticationContext: context, kSecReturnRef: true,
            kSecMatchLimit: kSecMatchLimitAll
        ]
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let keys = value as? [SecKey], keys.count == 1 else {
            throw Failure.denied
        }
        return keys[0]
    }

    private func publicPoint(_ key: SecKey) throws -> Data {
        guard let attrs = SecKeyCopyAttributes(key) as? [CFString: Any],
              attrs[kSecAttrTokenID] as? String == kSecAttrTokenIDSecureEnclave as String,
              attrs[kSecAttrAccessible] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String,
              attrs[kSecAttrAccessGroup] as? String == accessGroup,
              SecKeyIsAlgorithmSupported(key, .sign, .ecdsaSignatureMessageX962SHA256),
              let pub = SecKeyCopyPublicKey(key),
              let point = SecKeyCopyExternalRepresentation(pub, nil) as Data?,
              point.count == 65, point.first == 4 else { throw Failure.denied }
        return point
    }

    func createPublicPoint(recheck: () throws -> Void) throws -> Data {
        guard try lookup() == nil,
              let acl = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                        .privateKeyUsage, nil) else { throw Failure.denied }
        let attributes: [CFString: Any] = [
            kSecAttrTokenID: kSecAttrTokenIDSecureEnclave,
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
            kSecUseDataProtectionKeychain: true,
            kSecPrivateKeyAttrs: [
                kSecAttrIsPermanent: true, kSecAttrApplicationTag: tag,
                kSecAttrAccessGroup: accessGroup, kSecAttrSynchronizable: false,
                kSecAttrAccessControl: acl
            ] as [CFString: Any]
        ]
        try recheck()
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
              let saved = try lookup(), try publicPoint(saved) == publicPoint(key) else { throw Failure.denied }
        return try publicPoint(saved)
    }

    func signature(for challenge: InstallationChallenge, matching point: Data, recheck: () throws -> Void) throws -> Data {
        guard let key = try lookup(), try publicPoint(key) == point else { throw Failure.denied }
        try recheck()
        guard let der = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256,
                                              challenge.message as CFData, nil) else { throw Failure.denied }
        return der as Data
    }
}

/// Configure only on a fresh, suspended incoming connection. The OS enforces
/// this on every message. No team is configured and no connection is resumed.
private struct DesktopConnection {
    let connection: NSXPCConnection

    init(_ incoming: NSXPCConnection, trustedTeam: String) throws {
        guard trustedTeam.utf8.count == 10,
              trustedTeam.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }),
              incoming.effectiveUserIdentifier == geteuid() else {
            throw RoutineAuthentication.Failure.denied
        }
        incoming.setCodeSigningRequirement(
            "anchor apple generic and identifier \"studio.otherstuff.ambulando.mac\" " +
            "and certificate leaf[subject.OU] = \"\(trustedTeam)\" " +
            "and ! entitlement[\"com.apple.security.get-task-allow\"] exists")
        connection = incoming
    }
}
