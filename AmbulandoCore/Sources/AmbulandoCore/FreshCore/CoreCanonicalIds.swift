import Foundation
import CryptoKit

/// Cross-client canonical app IDs. These are names, never access grants; local state keeps the full transport/signer boundary.
public enum CoreCanonicalIds {
    public static func directMessage(workspace: String, app: String, participants: [String]) throws -> String {
        _ = try CoreValidation.uuid(workspace); _ = try CoreValidation.npub(app)
        guard (1...2).contains(participants.count), Set(participants).count == participants.count else { throw FreshCoreError("invalid_dm_participants") }
        for participant in participants { _ = try CoreValidation.npub(participant) }
        return nameUUID("ambulando.dm.v1|\(workspace)|\(app)|" + participants.sorted().joined(separator: "|"))
    }
    public static func directMessageScope(workspace: String, app: String, viewer: String) throws -> String {
        _ = try CoreValidation.uuid(workspace); _ = try CoreValidation.npub(app); _ = try CoreValidation.npub(viewer)
        return nameUUID("ambulando.dm-scope.v1|\(workspace)|\(app)|\(viewer)")
    }
    public static func textLineage(workspace: String, app: String, channel: String, message: String, object: String) throws -> String {
        _ = try CoreValidation.uuid(workspace); _ = try CoreValidation.npub(app)
        _ = try CoreValidation.uuid(channel); _ = try CoreValidation.uuid(message); _ = try CoreValidation.uuid(object)
        return nameUUID("ambulando.text-lineage.v1|\(workspace)|\(app)|\(channel):\(message):\(object)")
    }
    public static func personalInboxScope(workspace: String, app: String) throws -> String {
        _ = try CoreValidation.uuid(workspace); _ = try CoreValidation.npub(app)
        return nameUUID("ambulando.personal-inbox-scope.v1|\(workspace)|\(app)")
    }
    public static func personalInboxChannel(workspace: String, app: String, ownerNpub: String) throws -> String {
        _ = try CoreValidation.uuid(workspace); _ = try CoreValidation.npub(app); _ = try CoreValidation.npub(ownerNpub)
        return nameUUID("ambulando.personal-inbox-channel.v1|\(workspace)|\(app)|\(ownerNpub)")
    }
    public static func personalInboxBinding(workspace: String, app: String, ownerNpub: String) throws -> String {
        _ = try CoreValidation.uuid(workspace); _ = try CoreValidation.npub(app); _ = try CoreValidation.npub(ownerNpub)
        return nameUUID("ambulando.personal-inbox-binding.v1|\(workspace)|\(app)|\(ownerNpub)")
    }
    static func notificationName(_ name: String) -> String { nameUUID(name) }
    public static func deterministicNameUUID(_ name: String) -> String { nameUUID(name) }
    private static func nameUUID(_ name: String) -> String {
        // RFC4122 UUIDv3 over raw UTF-8 name bytes, with no namespace UUID prefix (Java nameUUIDFromBytes).
        var bytes = Array(Insecure.MD5.hash(data: Data(name.utf8)))
        bytes[6] = (bytes[6] & 0x0f) | 0x30; bytes[8] = (bytes[8] & 0x3f) | 0x80
        let h = bytes.map { String(format: "%02x", $0) }.joined()
        return String(h.prefix(8)) + "-" + String(h.dropFirst(8).prefix(4)) + "-" + String(h.dropFirst(12).prefix(4)) + "-" + String(h.dropFirst(16).prefix(4)) + "-" + String(h.dropFirst(20))
    }
}
