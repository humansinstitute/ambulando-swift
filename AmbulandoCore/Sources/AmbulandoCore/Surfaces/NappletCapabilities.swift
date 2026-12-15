import Foundation

/// Host runtime 4 capabilities. Declarations are generic: an application names its own suffix and
/// reference mapping, and NStack reviews any expansion. No application slug or schema lives here.
public struct NappletFileDeclaration: Equatable, Sendable {
    public static let name = "channel_files"
    public let suffix: String
    /// `nil` means every channel the viewer can already read in the installation's workspace.
    public let channels: Set<String>?
    public let operations: Set<String>
    public func allows(channel: String) -> Bool { channels?.contains(channel) ?? true }
}

public struct NappletMediaDeclaration: Equatable, Sendable {
    public static let name = "file_media"
    public let list: String
    public let file: String
    public let version: String
    public let types: Set<String>
    public let operations: Set<String>
}

public struct NappletHostCapabilities: Equatable, Sendable {
    public static let hostVersion = 4
    public let files: NappletFileDeclaration?
    public let media: NappletMediaDeclaration?

    public struct Unsupported: Error, Equatable { public let reason: String }

    static func value(_ resources: Set<String>, _ prefix: String) -> [String] {
        resources.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    public static func parse(_ manifest: NappletRuntimeManifest) throws -> Self {
        var files: NappletFileDeclaration?, media: NappletMediaDeclaration?
        for (key, c) in manifest.capabilities {
            switch (key, c.version) {
            case (NappletFileDeclaration.name, 1):
                let r = c.resources
                let suffix = value(r, "suffix:"), mime = value(r, "mime:"), named = value(r, "channel:")
                let all = r.contains("channels:accessible")
                guard suffix.count == 1, GenericJSON.matches(suffix[0], "^\\.[a-z0-9][a-z0-9._-]{0,62}"),
                      mime == ["application/json"], all != !named.isEmpty, named.count <= 32,
                      named.allSatisfy({ GenericJSON.uuid($0) && $0 == $0.lowercased() }),
                      r.count == 2 + (all ? 1 : named.count),
                      c.operations.isSubset(of: ["discover", "read"]), !c.operations.contains("read") || c.operations.contains("discover")
                else { throw Unsupported(reason: "This napplet's Files request is not one this host can safely grant.") }
                files = .init(suffix: suffix[0], channels: all ? nil : Set(named), operations: c.operations)
            case (NappletMediaDeclaration.name, 1):
                let r = c.resources
                let list = value(r, "list:"), file = value(r, "file:"), version = value(r, "version:"), types = value(r, "mime:")
                guard r.contains("source:channel_files"), list.count == 1, file.count == 1, version.count == 1,
                      [list[0], file[0], version[0]].allSatisfy(NappletRuntimeManifest.name), file[0] != version[0],
                      (1...8).contains(types.count),
                      types.allSatisfy({ GenericJSON.matches($0, "^(video|audio)/[a-z0-9][a-z0-9.+-]{0,62}") }),
                      r.count == 4 + types.count,
                      c.operations.isSubset(of: ["resolve", "present"]), !c.operations.contains("present") || c.operations.contains("resolve")
                else { throw Unsupported(reason: "This napplet's media request is not one this host can safely grant.") }
                media = .init(list: list[0], file: file[0], version: version[0], types: Set(types), operations: c.operations)
            default:
                if key == "nostr-dm" {
                    throw Unsupported(reason: "This host does not support the requested personal capabilities. DM read, decrypt, send, plaintext persistence and agent access require separate permissions and are unavailable through this runtime.")
                }
                throw Unsupported(reason: "This host does not support the requested capability \(key) v\(c.version).")
            }
        }
        if media != nil {
            guard files?.operations.contains("read") == true else {
                throw Unsupported(reason: "This napplet's media request needs a readable Files declaration.")
            }
        }
        return Self(files: files, media: media)
    }

    /// Plain-language access for the approval screen; every declared resource is shown.
    public var descriptions: [String] {
        var lines: [String] = []
        if let files {
            let place = files.channels == nil ? "channels you can open in this workspace" : "\(files.channels!.count) approved channel\(files.channels!.count == 1 ? "" : "s")"
            lines.append("Find JSON Files named *\(files.suffix) in \(place)" + (files.operations.contains("read") ? " and read the one you open." : "."))
        }
        if let media {
            let kinds = media.types.sorted().joined(separator: ", ")
            lines.append("Show revisions of the \(kinds) Files those documents list under “\(media.list)”" +
                         (media.operations.contains("present") ? ", and play one in the host player when you choose it." : "."))
        }
        return lines
    }
}

extension NappletRuntimeManifest {
    public var hostCapabilities: NappletHostCapabilities? { try? NappletHostCapabilities.parse(self) }
}

/// Error codes a capability operation returns to the frame. Denied and missing are deliberately the same.
public struct NappletBridgeFailure: Error, Equatable, Sendable {
    public static let codes: Set<String> = ["unavailable", "changed", "offline", "unsupported", "too_large", "gesture_required"]
    public let code: String
    public init(_ code: String) { self.code = Self.codes.contains(code) ? code : "unavailable" }
    public static let unavailable = Self("unavailable"), changed = Self("changed"), offline = Self("offline")
    public static let unsupported = Self("unsupported"), tooLarge = Self("too_large"), gestureRequired = Self("gesture_required")
    /// Network loss is reported as offline; every refusal or validation failure is unavailable.
    public static func from(_ error: Error) -> Self {
        if let known = error as? Self { return known }
        if ConnectionFailure.isTransient(error) { return .offline }
        return .unavailable
    }
    public var message: String {
        switch code {
        case "changed": "The File changed. Refresh before continuing."
        case "offline": "A connection is required to check access."
        case "unsupported": "This item is not supported on this device."
        case "too_large": "This item is too large to load on this device."
        case "gesture_required": "Open media from a tap or click."
        default: "This item is unavailable."
        }
    }
}
