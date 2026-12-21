import Foundation

public struct LocalAgentProfile: Codable, Equatable, Sendable {
    public var name: String
    public var displayName: String
    public var picture: String
    public var about: String

    public init(name: String = "", displayName: String = "", picture: String = "", about: String = "") {
        self.name = name
        self.displayName = displayName
        self.picture = picture
        self.about = about
    }

    init(content: String) {
        let metadata = Self.metadata(content) ?? [:]
        self.init(name: metadata["name"] as? String ?? "",
                  displayName: metadata["display_name"] as? String ?? metadata["displayName"] as? String ?? "",
                  picture: metadata["picture"] as? String ?? "",
                  about: metadata["about"] as? String ?? "")
    }

    static func metadata(_ content: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(content.utf8))) as? [String: Any]
    }

    func merging(into content: String) throws -> String {
        guard var metadata = Self.metadata(content) else { throw LocalAgentError.message("The existing Nostr profile is invalid.") }
        let fields = ["name": name, "display_name": displayName, "picture": picture, "about": about]
        for (key, rawValue) in fields {
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.utf8.count <= (key == "about" ? 4096 : 2048) else {
                throw LocalAgentError.message("A profile field is too long.")
            }
            if key == "picture", !value.isEmpty {
                guard let picture = URLComponents(string: value), picture.scheme?.lowercased() == "https",
                      let host = picture.host, !host.isEmpty, picture.user == nil, picture.password == nil else {
                    throw LocalAgentError.message("Use an HTTPS image URL for the avatar.")
                }
            }
            // Keep the common displayName alias in sync if the previous event used it.
            if key == "display_name", metadata["displayName"] != nil {
                metadata["displayName"] = value.isEmpty ? nil : value
            }
            metadata[key] = value.isEmpty ? nil : value
        }
        let data = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
        guard data.count <= 16_384 else { throw LocalAgentError.message("The profile is too large.") }
        return String(decoding: data, as: UTF8.self)
    }
}

public struct LocalAgentProfileSave: Codable, Sendable {
    public let profile: LocalAgentProfile
    public let published: Bool

    public init(profile: LocalAgentProfile, published: Bool) {
        self.profile = profile
        self.published = published
    }
}

struct LocalAgentProfileRelays: Sendable {
    // Use the same public relays Ambulando reads for kind-0 profiles.
    static let urls = ["wss://relay.primal.net", "wss://nos.lol", "wss://purplepag.es"].compactMap(URL.init(string:))
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)

    func latest(pubkey: String) async throws -> NostrEvent? {
        try await withThrowingTaskGroup(of: [NostrEvent]?.self) { group in
            for url in Self.urls { group.addTask { try? await read(url, pubkey: pubkey) } }
            var answered = false
            var events: [NostrEvent] = []
            for try await result in group {
                if let result { answered = true; events += result }
            }
            guard answered else { throw LocalAgentError.message("Could not read the existing profile from Nostr relays. Try again when online.") }
            return events.sorted(by: Self.newer).first
        }
    }

    static func newer(_ a: NostrEvent, _ b: NostrEvent) -> Bool {
        a.created_at != b.created_at ? a.created_at > b.created_at : a.id < b.id
    }

    static func accepted(_ frame: [Any], id: String) -> Bool {
        guard frame.count == 4, frame[0] as? String == "OK", frame[1] as? String == id,
              let flag = frame[2] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
              frame[3] is String else { return false }
        return flag.boolValue
    }

    func sendNote(_ event: NostrEvent, to url: URL, valid: @escaping @Sendable () -> Bool) async -> Bool {
        guard Self.urls.contains(url), valid() else { return false }
        return (try? await exchange(url, frame: ["EVENT", event.jsonObject], valid: valid) { socket in
            Self.accepted(try await Self.frame(socket), id: event.id)
        }) ?? false
    }

    func publish(_ event: NostrEvent) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            for url in Self.urls {
                group.addTask {
                    (try? await exchange(url, frame: ["EVENT", event.jsonObject]) { socket in
                        while true {
                            let frame = try await Self.frame(socket)
                            guard frame.first as? String == "OK", frame.count >= 3, frame[1] as? String == event.id else { continue }
                            return frame[2] as? Bool == true
                        }
                    }) ?? false
                }
            }
            var confirmed = false
            for await result in group { confirmed = confirmed || result }
            return confirmed
        }
    }

    private func read(_ url: URL, pubkey: String) async throws -> [NostrEvent] {
        let id = UUID().uuidString
        return try await exchange(url, frame: ["REQ", id, ["authors": [pubkey], "kinds": [0], "limit": 5]]) { socket in
            var events: [NostrEvent] = []
            while true {
                let frame = try await Self.frame(socket)
                guard frame.count >= 2, frame[1] as? String == id else { continue }
                switch frame[0] as? String {
                case "EOSE": return events
                case "CLOSED": throw URLError(.cannotLoadFromNetwork)
                case "EVENT":
                    guard frame.count >= 3, let object = frame[2] as? [String: Any],
                          let event = try? JSONDecoder().decode(NostrEvent.self, from: JSONSerialization.data(withJSONObject: object)),
                          event.pubkey == pubkey, event.kind == 0, event.content.utf8.count <= 16_384,
                          event.created_at <= Int64(Date().timeIntervalSince1970) + 900,
                          LocalAgentProfile.metadata(event.content) != nil, NostrSerialization.verify(event) else { continue }
                    events.append(event)
                    if events.count >= 20 { return events }
                default: continue
                }
            }
        }
    }

    private static func frame(_ socket: URLSessionWebSocketTask) async throws -> [Any] {
        switch try await socket.receive() {
        case .string(let text): return (try JSONSerialization.jsonObject(with: Data(text.utf8))) as? [Any] ?? []
        case .data(let data): return (try JSONSerialization.jsonObject(with: data)) as? [Any] ?? []
        @unknown default: return []
        }
    }

    private func exchange<T: Sendable>(_ url: URL, frame: [Any], valid: @escaping @Sendable () -> Bool = { true },
                                      receive: @escaping @Sendable (URLSessionWebSocketTask) async throws -> T) async throws -> T {
        let message = String(decoding: try JSONSerialization.data(withJSONObject: frame), as: UTF8.self)
        let socket = Self.session.webSocketTask(with: url)
        socket.maximumMessageSize = 64 * 1024
        socket.resume()
        return try await withThrowingTaskGroup(of: T.self) { group in
            defer { socket.cancel(with: .normalClosure, reason: nil); group.cancelAll() }
            group.addTask {
                guard valid() else { throw CancellationError() }
                try await socket.send(.string(message))
                return try await receive(socket)
            }
            group.addTask { try await Task.sleep(for: .seconds(6)); throw URLError(.timedOut) }
            guard let first = try await group.next() else { throw URLError(.cannotLoadFromNetwork) }
            return first
        }
    }
}
