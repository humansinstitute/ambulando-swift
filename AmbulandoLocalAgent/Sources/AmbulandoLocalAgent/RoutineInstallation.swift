import AppKit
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

/// One helper-owned attempt. No caller-supplied signing bytes or key handles.
final class RoutineInstallation<Store: InstallationCustody> {
    private let store: Store
    private let expected: InstallationSession
    private let authenticated: () throws -> InstallationSession?
    private let lock = NSLock()
    private var spent = false
    private typealias Failure = RoutineAuthentication.Failure

    fileprivate init(store: Store, expected: InstallationSession,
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

    /// One intentional setup request. Always reconcile persisted state before creation.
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

    func authorize(_ request: RoutineConsent, using attempt: RoutineAuthentication, inline: Data? = nil,
                   consent: () throws -> RoutineConsent?, head: () throws -> RoutineAuthority.Head,
                   executor: (NostrEventTemplate) throws -> NostrEvent,
                   now: () -> Int64) throws -> RoutineAuthorization {
        try begin()
        guard let point = Data(hexString: request.scope.installation) else { throw Failure.denied }
        let result = try attempt.authorize(
            request.operation, occurrence: request.occurrence, requested: request.scope,
            inline: inline, installation: Prover(helper: self, point: point),
            executor: { try check(); return try executor($0) },
            consent: { try check(); return try consent() },
            currentHead: { try check(); return try head() }, now: now)
        try check()
        return result
    }
}

enum MachineIssue: String, Error {
    case signing, profile, entitlement, service, locked, hardware, custody, ambiguous
    var message: String {
        switch self {
        case .signing: "Desktop and Routine service need matching Apple team signatures. Ad hoc builds cannot use Routines. Run scripts/mac-install.sh --preflight and install the signed release."
        case .profile: "Missing app or Routine service provisioning profile. Run scripts/mac-install.sh --preflight and reinstall."
        case .entitlement: "Missing or invalid app or service entitlements. Reinstall with scripts/mac-install.sh --require-dp-keychain."
        case .service: "Routine XPC service missing, rejected or timed out. Reopen the signed release and verify its embedded service."
        case .locked: "Keychain interaction is restricted. Unlock this Mac and try again."
        case .hardware: "Secure Enclave unavailable. Unlock and retry on a supported Mac."
        case .custody: "Could not verify the installation key. Unlock and retry. Keep existing keys intact."
        case .ambiguous: "Installation key state is ambiguous. Keep existing keys and request recovery before continuing."
        }
    }

    static func security(_ code: OSStatus) -> Self {
        switch code {
        case errSecMissingEntitlement: .entitlement
        case errSecInteractionNotAllowed, errSecAuthFailed: .locked
        default: .custody
        }
    }
}

// Serialize even across overlapping XPC processes. A persisted creation flag
// prevents a second generation if creation succeeded but readback failed.
enum InstallationSetup {
    static func ensure(at path: String, lookup: () throws -> Data?,
                       create: (() throws -> Void) throws -> Data) throws -> Data {
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw MachineIssue.custody }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw MachineIssue.custody }
        if let existing = try lookup() {
            // Cover keys from earlier versions as well as newly created keys.
            guard ftruncate(fd, 1) == 0 else { throw MachineIssue.custody }
            return existing
        }
        guard lseek(fd, 0, SEEK_END) == 0 else { throw MachineIssue.ambiguous }
        // Reserve immediately before the permanent Keychain operation. A crash,
        // uncertain failure or failed readback must reconcile before any retry.
        let point: Data
        do {
            point = try create {
                guard ftruncate(fd, 1) == 0, fsync(fd) == 0 else { throw MachineIssue.custody }
            }
        } catch let issue as MachineIssue where issue == .locked || issue == .entitlement {
            // Keychain explicitly refused creation. Only clear the reservation.
            guard ftruncate(fd, 0) == 0 else { throw MachineIssue.custody }
            throw issue
        }
        guard try lookup() == point else { throw MachineIssue.custody }
        return point
    }
}

/// File-private to the dedicated service. The signed
/// helper must supply its dedicated entitlement group from trusted build data.
private struct EnclaveCustody: InstallationCustody {
    let accessGroup: String
    var onCreation: () -> Void = {}
    private typealias Failure = RoutineAuthentication.Failure
    private let tag = Data("studio.otherstuff.ambulando.routines.installation.v2".utf8)

    fileprivate func lookup() throws -> SecKey? {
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
        guard status == errSecSuccess else { throw MachineIssue.security(status) }
        guard let keys = value as? [SecKey], keys.count == 1 else {
            throw MachineIssue.ambiguous
        }
        return keys[0]
    }

    fileprivate func publicPoint(_ key: SecKey) throws -> Data {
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
        try InstallationSetup.ensure(at: NSHomeDirectory() + "/.routine-installation-v2", lookup: {
            try recheck()
            return try lookup().map(publicPoint)
        }, create: { reserve in
            guard SecureEnclave.isAvailable else { throw MachineIssue.hardware }
            return try generate(recheck: recheck, reserve: reserve)
        })
    }

    private func generate(recheck: () throws -> Void, reserve: () throws -> Void) throws -> Data {
        guard let acl = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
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
        try reserve()
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            guard let failure = error?.takeRetainedValue() else { throw MachineIssue.custody }
            guard CFErrorGetDomain(failure) == kCFErrorDomainOSStatus else { throw MachineIssue.custody }
            throw MachineIssue.security(OSStatus(clamping: CFErrorGetCode(failure)))
        }
        onCreation()
        return try publicPoint(key)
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
/// this on every message. The signing team comes from the provisioned service.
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

public struct RoutineEnrollment: Codable, Sendable {
    let service, workspace, app, signer, channel, actor, fingerprint: String
    public init(service: String, workspace: String, app: String, signer: String, channel: String,
                actor: String, fingerprint: String) {
        self.service = service
        self.workspace = workspace
        self.app = app
        self.signer = signer
        self.channel = channel
        self.actor = actor
        self.fingerprint = fingerprint
    }

    func body(point: Data, sign: (InstallationChallenge) throws -> Data) throws -> Data {
        guard [workspace, channel, actor].allSatisfy(isLowercaseUUID),
              [service, app, signer].allSatisfy({ NostrKeys.publicKeyHex(npub: $0).flatMap(NostrKeys.npub(publicKeyHex:)) == $0 }),
              fingerprint == SHA256Hex.of(point), point.count == 65
        else { throw RoutineError.unsupportedAuthority }
        let key = try P256.Signing.PublicKey(x963Representation: point)
        let intent = ["action": "enroll", "channel_id": channel, "executor_id": actor,
                      "device_suite": InstallationChallenge.suite, "public_key": point.hexString,
                      "verified_fingerprint": fingerprint]
        let challenge = try InstallationChallenge(service: service, workspace: workspace, app: app, signer: signer,
            fingerprint: fingerprint, timestamp: Int64(Date().timeIntervalSince1970),
            nonce: Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }), intent: intent, size: nil)
        let proof = try challenge.proof(der: sign(challenge), key: key)
        return try JSONSerialization.data(withJSONObject: ["intent": intent, "proof": proof], options: .sortedKeys)
    }
}

@objc private protocol RoutineSetupIPC {
    func execute(_ payload: Data, reply: @escaping @Sendable (Data?) -> Void)
    func enrollment(_ request: Data, reply: @escaping (Data?) -> Void)
    func publicPoint(create: Bool, reply: @escaping (Data?) -> Void)
}

private let serviceID = "studio.otherstuff.ambulando.mac.routines"

private final class SetupEndpoint: NSObject, RoutineSetupIPC, @unchecked Sendable {
    let store: EnclaveCustody
    private let lock = NSLock()
    private static let setupLock = NSLock()
    private var socket: Int32 = -1
    private var live = true
    private var used = false
    private let session = InstallationSession(connection: UUID(), epoch: UUID(), peer: .desktop)

    init(group: String) { store = EnclaveCustody(accessGroup: group) }
    func invalidate() {
        lock.withLock {
            live = false
            if socket >= 0 { shutdown(socket, SHUT_RDWR) }
        }
    }

    func execute(_ payload: Data, reply: @escaping @Sendable (Data?) -> Void) {
        guard payload.count <= 524288, lock.withLock({ if !live || used { return false }; used = true; return true })
        else { reply(nil); return }
        DispatchQueue.global(qos: .utility).async {
            reply(try? self.forward(JSONDecoder().decode(RoutineLaunch.self, from: payload)))
        }
    }

    private func forward(_ launch: RoutineLaunch) throws -> Data {
        let graph = try launch.graph()
        let scope = launch.scope
        guard let home = getpwuid(getuid())?.pointee.pw_dir, let key = try store.lookup(),
              try store.publicPoint(key).hexString == scope.installation else { throw RoutineError.unsupportedAuthority }
        let root = URL(fileURLWithPath: String(cString: home)).appendingPathComponent("Library/Application Support/AmbulandoLocalAgent")
        let host = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Helpers/AmbulandoAgentHost.app")
        let fd = try AgentKeyChannel.socketAt(root, server: false, name: "routine.sock")
        defer { lock.withLock { socket = -1 }; close(fd) }
        try AgentKeyChannel.authenticate(fd, expected: host)
        try lock.withLock {
            guard live else { throw RoutineError.unsupportedAuthority }
            socket = fd
        }
        let pipe = RoutinePipe(fd: fd)
        if launch.trigger == "manual" { try pipe.awaitManualRun() }
        try pipe.write(.init(request: launch))
        var claims = [String: String]()
        var finished = Set<String>()
        for _ in 0..<(graph.count * 6 + 1) {
            let frame = try pipe.read()
            guard lock.withLock({ live }) else { throw RoutineError.unsupportedAuthority }
            if let output = frame.output, finished.count == graph.count || (launch.trigger == "api" && claims.isEmpty && output == Data("{}".utf8)) { return output }
            guard let intent = frame.intent, let subject = intent["subject_id"], let scope = graph[subject],
                  !finished.contains(subject), let stamp = frame.timestamp,
                  abs(Double(stamp) - Date().timeIntervalSince1970) <= 60,
                  let nonce = frame.nonce.flatMap(Data.init(hexString:)),
                  let id = intent["occurrence_id"], isLowercaseUUID(id),
                  let previous = intent["previous_id"], isLowercaseUUID(previous)
            else { throw RoutineError.unsupportedAuthority }
            try scope.checkPins(intent)
            switch intent["action"] {
            case "claim" where claims[subject] == nil && intent.count == 12: claims[subject] = id
            case "renew" where claims[subject] == id && intent.count == 12: break
            case "complete" where claims[subject] == id && intent.count == 13:
                guard intent["result_sha256"]?.wholeMatch(of: /[0-9a-f]{64}/) != nil
                else { throw RoutineError.invalidResult }
                finished.insert(subject)
            default: throw RoutineError.unsupportedAuthority
            }
            let challenge = try InstallationChallenge(scope: scope, timestamp: stamp, nonce: nonce, intent: intent, size: nil)
            let signature = try store.signature(for: challenge, matching: keyPoint(scope)) {
                guard self.lock.withLock({ self.live }) else { throw RoutineError.unsupportedAuthority }
            }
            try pipe.write(.init(signature: signature))
        }
        throw RoutineError.writeUnconfirmed
    }

    private func keyPoint(_ scope: RoutineAuthority) throws -> Data {
        guard let point = Data(hexString: scope.installation) else { throw RoutineError.unsupportedAuthority }
        return point
    }

    func enrollment(_ request: Data, reply: @escaping (Data?) -> Void) {
        guard request.count <= 2048, lock.withLock({ if !live || used { return false }; used = true; return true })
        else { reply(nil); return }
        do {
            let enrollment = try JSONDecoder().decode(RoutineEnrollment.self, from: request)
            guard let key = try store.lookup() else { reply(nil); return }
            let point = try store.publicPoint(key)
            let body = try enrollment.body(point: point) { challenge in
                try store.signature(for: challenge, matching: point) {
                    guard self.lock.withLock({ self.live }) else { throw RoutineError.unsupportedAuthority }
                }
            }
            reply(lock.withLock { live ? body : nil })
        } catch { reply(nil) }
    }

    func publicPoint(create: Bool, reply: @escaping (Data?) -> Void) {
        guard lock.withLock({ if !live || used { return false }; used = true; return true })
        else { reply(nil); return }
        let current = { self.lock.withLock { self.live ? self.session : nil } }
        do {
            if create {
                var created = false
                var custody = store
                custody.onCreation = { created = true }
                let helper = RoutineInstallation(store: custody, expected: session, authenticated: current)
                let point = try Self.setupLock.withLock { try helper.setup(approved: current) }
                // Local setup response only. Execution and enrolment always use the raw point.
                reply(created ? Data([1]) + point : point)
            } else if let key = try store.lookup(), current() != nil {
                reply(try store.publicPoint(key))
            } else { reply(nil) }
        } catch {
            let issue = error as? MachineIssue ?? .custody
            reply(Data(issue.rawValue.utf8))
        }
    }
}

public final class RoutineServiceListener: NSObject, NSXPCListenerDelegate {
    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard case let .ready(team, _, group) = MacAgentSigningPrerequisiteChecker().check(
            expectedBundleIdentifier: serviceID, forbiddenAccessGroupSuffixes: [".mac", ".agent-host"]),
            let task = SecTaskCreateFromSelf(nil),
            SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) as? [String] == [group],
            SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil) as? Bool == true,
            SecTaskCopyValueForEntitlement(task, "com.apple.security.cs.disable-library-validation" as CFString, nil) == nil,
            (try? DesktopConnection(connection, trustedTeam: team)) != nil
        else { return false }
        let endpoint = SetupEndpoint(group: group)
        connection.exportedInterface = NSXPCInterface(with: RoutineSetupIPC.self)
        connection.exportedObject = endpoint
        let center = NSWorkspace.shared.notificationCenter
        let sleep = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in endpoint.invalidate() }
        let locked = DistributedNotificationCenter.default().addObserver(
            forName: .init("com.apple.screenIsLocked"), object: nil, queue: nil) { _ in endpoint.invalidate() }
        connection.invalidationHandler = {
            endpoint.invalidate()
            center.removeObserver(sleep)
            DistributedNotificationCenter.default().removeObserver(locked)
        }
        connection.interruptionHandler = { endpoint.invalidate() }
        connection.resume()
        return true
    }
}

public enum RoutineSetup {
    private final class Response: @unchecked Sendable {
        let lock = NSLock()
        var continuation: CheckedContinuation<Data?, Never>?
        let connection = NSXPCConnection(serviceName: serviceID)
        func finish(_ point: Data?) {
            let pending = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            guard let pending else { return }
            connection.invalidate()
            pending.resume(returning: point)
        }
    }

    static func prerequisites(team: String?, profiles: Bool, service: Bool, matchingSigner: Bool, group: Bool) -> MachineIssue? {
        guard let team, team.wholeMatch(of: /[A-Z0-9]{10}/) != nil else { return .signing }
        guard service else { return .service }
        guard matchingSigner else { return .signing }
        guard profiles else { return .profile }
        return group ? nil : .entitlement
    }

    // These checks explain a broken install. XPC still authenticates both
    // running peers independently before any access to service custody.
    private static func signingInfo(_ bundle: URL) -> [String: Any] {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
        else { return [:] }
        return info as? [String: Any] ?? [:]
    }

    public static func ensureMachine() async -> (fingerprint: String, message: String) {
        let app = Bundle.main.bundleURL.appendingPathComponent("Contents")
        let xpc = app.appendingPathComponent("XPCServices/\(serviceID).xpc")
        let desktop = signingInfo(Bundle.main.bundleURL)
        let service = signingInfo(xpc)
        let team = desktop[kSecCodeInfoTeamIdentifier as String] as? String
        func isolated(_ info: [String: Any], _ identifier: String) -> Bool {
            guard let team, let ent = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any] else { return false }
            let group = team + "." + identifier
            return ent["com.apple.developer.team-identifier"] as? String == team &&
                ent["com.apple.application-identifier"] as? String == group &&
                ent["keychain-access-groups"] as? [String] == [group] &&
                ent["com.apple.security.app-sandbox"] as? Bool == true &&
                ent["com.apple.security.get-task-allow"] == nil
        }
        let files = FileManager.default
        if let issue = prerequisites(team: team,
            profiles: [app, xpc.appendingPathComponent("Contents")].allSatisfy {
                files.fileExists(atPath: $0.appendingPathComponent("embedded.provisionprofile").path)
            }, service: files.isExecutableFile(atPath: xpc.appendingPathComponent("Contents/MacOS/AmbulandoRoutineService").path),
            matchingSigner: service[kSecCodeInfoTeamIdentifier as String] as? String == team,
            group: isolated(desktop, "studio.otherstuff.ambulando.mac") && isolated(service, serviceID)) {
            return ("", issue.message)
        }
        guard let data = await exchange(create: true) else { return ("", MachineIssue.service.message) }
        if let issue = MachineIssue(rawValue: String(decoding: data, as: UTF8.self)) { return ("", issue.message) }
        let created = data.count == 66 && data.first == 1
        let point = created ? Data(data.dropFirst()) : data
        guard point.count == 65, (try? P256.Signing.PublicKey(x963Representation: point)) != nil
        else { return ("", MachineIssue.custody.message) }
        let status = created ? "Created this Mac’s first installation key." : "Reused this Mac’s installation key."
        return (SHA256Hex.of(point), status + " Verify the fingerprint independently before enrolment.")
    }

    public static func fingerprint() async -> String? {
        guard let point = await exchange(create: false), point.count == 65,
              (try? P256.Signing.PublicKey(x963Representation: point)) != nil else { return nil }
        return SHA256Hex.of(point)
    }

    public static func enrollment(_ request: RoutineEnrollment) async throws -> Data {
        guard let body = await exchange(create: false, enrollment: try JSONEncoder().encode(request))
        else { throw RoutineError.unsupportedAuthority }
        return body
    }

    public static func execute(_ request: RoutineLaunch) async throws -> Data {
        let journal = try AttemptJournal(root: AttemptJournal.root(), scope: request.scope)
        return try await journal.perform(request.source) {
            _ = try request.graph()
            guard let output = await exchange(create: false, run: try JSONEncoder().encode(request), manual: request.trigger == "manual")
            else { throw AgentKeyChannel.Failure.unavailable }
            return output
        }
    }

    private static func exchange(create: Bool, enrollment: Data? = nil, run: Data? = nil, manual: Bool = false) async -> Data? {
        guard let task = SecTaskCreateFromSelf(nil),
              let team = SecTaskCopyValueForEntitlement(task, "com.apple.developer.team-identifier" as CFString, nil) as? String,
              team.wholeMatch(of: /[A-Z0-9]{10}/) != nil else { return nil }
        return await withCheckedContinuation { continuation in
            let response = Response()
            response.continuation = continuation
            let connection = response.connection
            connection.setCodeSigningRequirement(
                "anchor apple generic and identifier \"\(serviceID)\" and certificate leaf[subject.OU] = \"\(team)\" and ! entitlement[\"com.apple.security.get-task-allow\"] exists")
            connection.remoteObjectInterface = NSXPCInterface(with: RoutineSetupIPC.self)
            connection.invalidationHandler = { response.finish(nil) }
            connection.interruptionHandler = { response.finish(nil) }
            connection.resume()
            if !manual {
                DispatchQueue.global().asyncAfter(deadline: .now() + (run == nil ? 10 : 120)) { response.finish(nil) }
            }
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in response.finish(nil) }) as? RoutineSetupIPC
            else { response.finish(nil); return }
            if let run { proxy.execute(run) { response.finish($0) } }
            else if let enrollment { proxy.enrollment(enrollment) { response.finish($0) } }
            else { proxy.publicPoint(create: create) { response.finish($0) } }
        }
    }
}
