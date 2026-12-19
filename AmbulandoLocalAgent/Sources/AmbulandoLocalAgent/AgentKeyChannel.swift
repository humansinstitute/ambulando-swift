import CryptoKit
import Darwin
import Foundation
import Security

/// A separate, single-purpose bootstrap channel. Neither the HTTP bearer nor files
/// in the host directory authorize delivery of a key. No secret is serialized to disk.
public enum AgentKeyChannel {
    public enum Failure: Error { case unavailable, peer, needsImport, rejected }
    private enum Op: UInt8 { case supply = 1, automatic, userImport, key, commit, blocked, ready }

    static func socketAt(_ root: URL, server: Bool, name socketName: String = "key.sock") throws -> Int32 {
        var addr = sockaddr_un()
        let path = root.appendingPathComponent(socketName).path
        let name = Array(path.utf8) + [UInt8(0)]
        guard name.count <= MemoryLayout.size(ofValue: addr.sun_path) else { throw Failure.unavailable }
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout.size(ofValue: addr))
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: name) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.unavailable }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        if server { unlink(path) }
        let size = socklen_t(addr.sun_len)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                server ? Darwin.bind(fd, $0, size) : Darwin.connect(fd, $0, size)
            }
        }
        guard rc == 0, !server || (chmod(path, 0o600) == 0 && listen(fd, 4) == 0) else {
            close(fd)
            throw Failure.unavailable
        }
        return fd
    }

    static func authenticate(_ fd: Int32, expected: URL) throws {
        var one: Int32 = 1
        var timeout = timeval(tv_sec: 120, tv_usec: 0)
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout.size(ofValue: token))
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == MemoryLayout<audit_token_t>.size, token.val.1 == geteuid()
        else { throw Failure.peer }
        let attributes = [kSecGuestAttributeAudit as String: Data(bytes: &token, count: Int(length))]
        var guest: SecCode?
        var disk: SecStaticCode?
        var info: CFDictionary?
        var requirement: SecRequirement?
        let flags = SecCSFlags()
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, flags, &guest) == errSecSuccess,
              let guest,
              SecStaticCodeCreateWithPath(expected as CFURL, flags, &disk) == errSecSuccess, let disk,
              SecCodeCopySigningInformation(disk, [], &info) == errSecSuccess,
              let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data, hash.count == 20
        else { throw Failure.peer }
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        guard SecRequirementCreateWithString("cdhash H\"\(hex)\"" as CFString, flags, &requirement) == errSecSuccess,
              let requirement, SecCodeCheckValidity(guest, flags, requirement) == errSecSuccess
        else { throw Failure.peer }
    }

    private static func sendOp(_ fd: Int32, _ op: Op, key: Data = Data()) throws {
        let frame = Data([op.rawValue]) + key
        guard frame.withUnsafeBytes({ Darwin.send(fd, $0.baseAddress, $0.count, 0) }) == frame.count else {
            throw Failure.rejected
        }
    }

    private static func receive(_ fd: Int32, count: Int = 1) throws -> Data {
        var data = Data(count: count)
        guard data.withUnsafeMutableBytes({ recv(fd, $0.baseAddress, count, MSG_WAITALL) }) == count else {
            throw Failure.rejected
        }
        return data
    }

    public static func unlock(root: URL, helper: URL, userImport: Bool,
                              read: () throws -> Data?, save: (Data) throws -> Void) throws {
        let fd = try socketAt(root, server: false)
        defer { close(fd) }
        try authenticate(fd, expected: helper)
        if let key = try read() {
            guard key.count == 32 else { throw Failure.rejected }
            try sendOp(fd, .supply, key: key)
        } else {
            try sendOp(fd, userImport ? .userImport : .automatic)
            let response = try receive(fd).first
            if response == Op.blocked.rawValue { throw Failure.needsImport }
            guard response == Op.key.rawValue else { throw Failure.rejected }
            try save(receive(fd, count: 32))
            try sendOp(fd, .commit)
        }
        guard try receive(fd).first == Op.ready.rawValue else { throw Failure.rejected }
    }

    static func exchange(_ fd: Int32, existing: Bool, silent: () throws -> Data?,
                         retrySilent: () throws -> Data?, verify: (Data) throws -> Void) throws -> Data {
        let key: Data
        let op = Op(rawValue: try receive(fd)[0])
        switch op {
        case .supply:
            key = try receive(fd, count: 32)
            try verify(key)
        case .automatic, .userImport:
            do {
                if let old = try (op == .userImport ? retrySilent() : silent()) {
                    key = old
                } else if !existing && op == .automatic {
                    key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
                } else {
                    throw Failure.rejected
                }
            } catch {
                try sendOp(fd, .blocked)
                throw Failure.needsImport
            }
            try verify(key)
            try sendOp(fd, .key, key: key)
            guard try receive(fd)[0] == Op.commit.rawValue else { throw Failure.rejected }
        default: throw Failure.rejected
        }
        return key
    }

    public static func prepare(root: URL, store: EncryptedLocalAgentSecretStore,
                               keys: AgentDataProtectionWrappingKeyStore) throws {
        try store.checkCompatibility()
        let existing = store.storedBackend()
        guard existing == .loginKeychain || (existing == nil && !store.signingStatus().isDataProtectionReady)
        else { return }
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard app.lastPathComponent.hasSuffix(".app"),
              Bundle(url: app)?.bundleIdentifier == "studio.otherstuff.ambulando.mac" else { throw Failure.peer }
        // An existing independently authorized installation can still boot at login.
        let independent = try? keys.loadKey(for: .loginKeychain)
        if let independent {
            try store.verifyAgentKey(independent)
            if store.signingStatus().isDataProtectionReady { return }
        }
        let listener = try socketAt(root, server: true)
        let serve: @Sendable () -> Void = {
            defer {
                close(listener)
                unlink(root.appendingPathComponent("key.sock").path)
            }
            while true {
                let fd = accept(listener, nil, nil)
                if fd < 0 { if errno == EINTR { continue }; exit(1) }
                defer { close(fd) }
                do {
                    try authenticate(fd, expected: app)
                    let key = try exchange(fd, existing: existing != nil,
                        silent: { try keys.loadKey(for: .loginKeychain) },
                        retrySilent: { try keys.importIndependentKey() },
                        verify: store.verifyAgentKey)
                    try keys.acceptAgentKey(key)
                    try sendOp(fd, .ready)
                    return
                } catch { continue }
            }
        }
        if independent != nil { DispatchQueue.global().async(execute: serve) }
        else { serve() }
    }
}
