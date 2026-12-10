#if os(macOS) || os(iOS)
import Foundation
import Darwin

public enum MacFipsError: LocalizedError {
    case consent, interfaceUnavailable, revoked, io, malformed
    public var errorDescription: String? {
        switch self {
        case .consent: "Confirm this FIPS host in Connect before using it. No other transport was attempted."
        case .interfaceUnavailable:
            #if os(iOS)
            "Start Ambulando FIPS and wait for it to connect."
            #else
            "Start the installed FIPS daemon with its active mesh interface. Ambulando needs exactly one fd00::/8 utun interface; Nostr Browser is not required."
            #endif
        case .revoked: "The FIPS connection was revoked or its mesh interface changed. Confirm the host again."
        case .io: "The pinned FIPS peer could not be reached. No HTTPS, DNS or proxy fallback was attempted."
        case .malformed: "The FIPS peer returned an invalid HTTP response."
        }
    }
}

/// Native transport over a verified local FIPS tunnel interface.
/// Each socket is bound to the captured interface and numeric peer address, without DNS or proxies.
public final class NativeFipsTransport: HTTPTransport, EventStreamTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var grants = Set<String>()
    private var unlocked = false
    private var connections: [UUID: FipsSocket] = [:]
    private let http = URLSessionTransport()
    private let events = URLSessionEventStreamTransport()
    #if os(iOS)
    private var tunnelAddress: Data?

    /// Only the app's own connected provider can supply its interface address.
    @discardableResult
    public func setTunnelAddress(_ ipv6: String?) -> Bool {
        let address = ipv6.flatMap { text -> Data? in
            var bytes = in6_addr()
            guard inet_pton(AF_INET6, text, &bytes) == 1 else { return nil }
            return withUnsafeBytes(of: &bytes) { $0.first == 0xfd ? Data($0) : nil }
        }
        let sockets = lock.withLock { () -> [FipsSocket] in
            guard tunnelAddress != address else { return [] }
            tunnelAddress = address
            let sockets = Array(connections.values)
            connections.removeAll()
            return sockets
        }
        sockets.forEach { $0.cancel() }
        return address != nil
    }
    #endif

    public init() {}

    /// The owner fences permission synchronously before its asynchronous identity-lock work begins.
    public func setUnlocked(_ value: Bool) {
        lock.withLock { unlocked = value }
        if !value { revoke() }
    }
    public func approve(_ origin: TowerOrigin) {
        if origin.isFips { lock.withLock { if unlocked { _ = grants.insert(origin.description) } } }
    }
    public func isApproved(_ origin: TowerOrigin) -> Bool { lock.withLock { unlocked && grants.contains(origin.description) } }
    public func revoke(_ origin: String? = nil) {
        let sockets = lock.withLock { () -> [FipsSocket] in
            if let origin { grants.remove(origin) } else { grants.removeAll() }
            let selected = connections.filter { origin == nil || $0.value.endpoint.origin == origin }
            for key in selected.keys { connections.removeValue(forKey: key) }
            return Array(selected.values)
        }
        sockets.forEach { $0.cancel() }
    }
    private func socket(_ request: URLRequest) throws -> FipsSocket {
        guard let url = request.url else { throw TowerError.unsafeOrigin }
        let endpoint = try FipsEndpoint(url)
        return try lock.withLock {
            guard unlocked, grants.contains(endpoint.origin) else { throw MacFipsError.consent }
            #if os(iOS)
            guard let tunnelAddress else { throw MacFipsError.interfaceUnavailable }
            let mesh = try FipsInterface.active(address: tunnelAddress)
            #else
            let mesh = try FipsInterface.active()
            #endif
            let value = FipsSocket(endpoint: endpoint, mesh: mesh)
            connections[value.id] = value
            return value
        }
    }
    private func retire(_ socket: FipsSocket) { _ = lock.withLock { connections.removeValue(forKey: socket.id) }; socket.cancel() }
    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, FipsEndpoint.isProtected(url) else { return try await http.send(request) }
        let socket = try socket(request)
        defer { retire(socket) }
        return try await withTaskCancellationHandler {
            try await Task.detached {
                let (head, reader) = try socket.open(request)
                var data = Data()
                while let chunk = try reader.next() {
                    guard data.count + chunk.count <= 140 * 1024 * 1024 else { throw MacFipsError.malformed }
                    data.append(chunk)
                }
                return (data, head)
            }.value
        } onCancel: { socket.cancel() }
    }
    public func open(_ request: URLRequest) async throws -> (HTTPURLResponse, EventChunks) {
        guard let url = request.url, FipsEndpoint.isProtected(url) else { return try await events.open(request) }
        let socket = try socket(request)
        do {
            let (head, reader) = try await withTaskCancellationHandler {
                try await Task.detached { try socket.open(request) }.value
            } onCancel: { socket.cancel() }
            return (head, EventChunks(next: { [weak self] in
                do {
                    let value = try await withTaskCancellationHandler {
                        try await Task.detached { try reader.next() }.value
                    } onCancel: { socket.cancel() }
                    if value == nil { self?.retire(socket) }
                    return value
                } catch { self?.retire(socket); throw error }
            }, cancel: { [weak self] in self?.retire(socket) }))
        } catch { retire(socket); throw error }
    }
}

#if os(macOS)
public typealias MacFipsTransport = NativeFipsTransport
#endif

/// Capture the complete local address as well as the interface index: reusing an utun name is not renewal.
struct FipsInterface: Equatable, Sendable {
    let name: String
    let index: UInt32
    let localAddress: Data
    /// Every up utun carrying a /128 fd00::/8 address. Exactly one is required to use FIPS.
    static func candidates() throws -> [FipsInterface] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { throw MacFipsError.interfaceUnavailable }
        defer { freeifaddrs(list) }
        var result: [FipsInterface] = []
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let node = current {
            defer { current = node.pointee.ifa_next }
            let value = node.pointee
            guard let address = value.ifa_addr, address.pointee.sa_family == UInt8(AF_INET6),
                  value.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let name = String(cString: value.ifa_name)
            guard name.hasPrefix("utun") else { continue }
            var ipv6 = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
            let bytes = withUnsafeBytes(of: &ipv6) { Data($0) }
            guard bytes.first == 0xfd, let mask = value.ifa_netmask, mask.pointee.sa_family == UInt8(AF_INET6) else { continue }
            var netmask = UnsafeRawPointer(mask).assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
            // FIPS configures its identity address as /128. Exclude unrelated ULA VPNs such as Tailscale /48.
            guard withUnsafeBytes(of: &netmask, { $0.allSatisfy { $0 == 0xff } }) else { continue }
            result.append(FipsInterface(name: name, index: if_nametoindex(value.ifa_name), localAddress: bytes))
        }
        return result
    }
    static func active(address: Data? = nil) throws -> FipsInterface {
        let result = try candidates().filter { address == nil || $0.localAddress == address }
        guard result.count == 1, result[0].index > 0 else { throw MacFipsError.interfaceUnavailable }
        return result[0]
    }
}

fileprivate final class FipsSocket: @unchecked Sendable {
    let id = UUID()
    let endpoint: FipsEndpoint
    private let mesh: FipsInterface
    private var requiredAddress: Data? {
        #if os(iOS)
        mesh.localAddress
        #else
        nil
        #endif
    }
    private let lock = NSLock()
    private var descriptor: Int32 = -1
    private var cancelled = false
    init(endpoint: FipsEndpoint, mesh: FipsInterface) {
        self.endpoint = endpoint
        self.mesh = mesh
    }
    deinit { close() }
    func cancel() {
        lock.withLock {
            cancelled = true
            if descriptor >= 0 { Darwin.shutdown(descriptor, SHUT_RDWR) }
        }
    }
    func check() throws {
        guard !lock.withLock({ cancelled }), try FipsInterface.active(address: requiredAddress) == mesh else { throw MacFipsError.revoked }
    }
    func open(_ request: URLRequest) throws -> (HTTPURLResponse, FipsBodyReader) {
        try check()
        guard let url = request.url, try FipsEndpoint(url) == endpoint,
              request.httpBodyStream == nil else { throw MacFipsError.malformed }
        let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MacFipsError.io }
        // Only this worker closes fd. Cancellation shuts it down but cannot race fd reuse.
        lock.withLock { descriptor = fd }
        var index = mesh.index
        var noSignal: Int32 = 1
        guard setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &index, socklen_t(MemoryLayout.size(ofValue: index))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0 else { throw MacFipsError.io }
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = UInt16(endpoint.port).bigEndian
        _ = withUnsafeMutableBytes(of: &address.sin6_addr) { endpoint.address.copyBytes(to: $0) }
        let old = fcntl(fd, F_GETFL)
        guard fcntl(fd, F_SETFL, old | O_NONBLOCK) == 0 else { throw MacFipsError.io }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        if connected != 0 {
            guard errno == EINPROGRESS else { throw MacFipsError.io }
            try wait(fd, events: Int16(POLLOUT), seconds: 15)
            var error: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else { throw MacFipsError.io }
        }
        try check()
        var connectedPeer = sockaddr_in6(), peerSize = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let peerResult = withUnsafeMutablePointer(to: &connectedPeer) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &peerSize) }
        }
        var boundIndex: UInt32 = 0, indexSize = socklen_t(MemoryLayout<UInt32>.size)
        let actualAddress = withUnsafeBytes(of: &connectedPeer.sin6_addr) { Data($0) }
        guard peerResult == 0, connectedPeer.sin6_family == sa_family_t(AF_INET6), actualAddress == endpoint.address,
              Int(UInt16(bigEndian: connectedPeer.sin6_port)) == endpoint.port,
              getsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &boundIndex, &indexSize) == 0, boundIndex == mesh.index else { throw MacFipsError.revoked }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.scheme = nil; components.host = nil; components.port = nil
        let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        let target = path + (components.percentEncodedQuery.map { "?" + $0 } ?? "")
        let method = request.httpMethod ?? "GET"
        guard method.utf8.allSatisfy({ (65...90).contains($0) }) else { throw MacFipsError.malformed }
        let body = request.httpBody ?? Data()
        var wire = "\(method) \(target) HTTP/1.1\r\nHost: \(endpoint.host)" + (endpoint.port == 80 ? "" : ":\(endpoint.port)") + "\r\nConnection: close\r\n"
        for (key, value) in request.allHTTPHeaderFields ?? [:] {
            guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) && $0 != 58 }), value.utf8.allSatisfy({ $0 == 9 || $0 >= 32 && $0 != 127 }) else { throw MacFipsError.malformed }
            if !["host", "connection", "content-length", "transfer-encoding", "accept-encoding"].contains(key.lowercased()) { wire += "\(key): \(value)\r\n" }
        }
        wire += "Accept-Encoding: identity\r\nContent-Length: \(body.count)\r\n\r\n"
        try write(Data(wire.utf8)); try write(body)
        var buffer = Data()
        let marker = Data("\r\n\r\n".utf8)
        while buffer.range(of: marker) == nil {
            guard buffer.count <= 65536, let chunk = try read(), !chunk.isEmpty else { throw MacFipsError.malformed }
            buffer.append(chunk)
        }
        let boundary = buffer.range(of: marker)!
        let headData = buffer[..<boundary.lowerBound]
        let parsed = try FipsHTTPHead.parse(Data(headData), url: url)
        let reader = FipsBodyReader(socket: self, initial: Data(buffer[boundary.upperBound...]), head: parsed, method: method)
        return (parsed.response, reader)
    }
    private func wait(_ fd: Int32, events: Int16, seconds: Int) throws {
        // Short polls allow interface/revocation checks even while the peer is silent.
        for _ in 0..<(seconds * 4) {
            try check()
            var item = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&item, 1, 250)
            if result > 0 { return }
            if result < 0 && errno != EINTR { throw MacFipsError.io }
        }
        throw MacFipsError.io
    }
    private func write(_ data: Data) throws {
        var offset = 0
        while offset < data.count {
            try wait(descriptor, events: Int16(POLLOUT), seconds: 45)
            let sent = data.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress!.advanced(by: offset), data.count - offset, 0) }
            if sent < 0 && [EAGAIN, EINTR].contains(errno) { continue }
            guard sent > 0 else { throw MacFipsError.io }
            offset += sent
        }
    }
    func read() throws -> Data? {
        try wait(descriptor, events: Int16(POLLIN), seconds: 90)
        var buffer = [UInt8](repeating: 0, count: 16384)
        let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
        try check()
        guard count >= 0 else { throw MacFipsError.io }
        return count == 0 ? nil : Data(buffer.prefix(count))
    }
    func close() {
        lock.withLock {
            if descriptor >= 0 { Darwin.close(descriptor); descriptor = -1 }
            cancelled = true
        }
    }
}

struct FipsHTTPHead {
    let response: HTTPURLResponse
    let chunked: Bool
    let length: Int?
    static func parse(_ data: Data, url: URL) throws -> FipsHTTPHead {
        guard data.count <= 65536, let text = String(data: data, encoding: .utf8) else { throw MacFipsError.malformed }
        var lines = text.components(separatedBy: "\r\n")
        let status = lines.removeFirst().split(separator: " ")
        guard status.count >= 2, ["HTTP/1.0", "HTTP/1.1"].contains(status[0]), let code = Int(status[1]), (200...599).contains(code) else { throw MacFipsError.malformed }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), !line.hasPrefix(" "), !line.hasPrefix("\t") else { throw MacFipsError.malformed }
            let key = String(line[..<colon]).lowercased(), value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard headers[key] == nil else { throw MacFipsError.malformed }
            headers[key] = value
        }
        let transfer = headers["transfer-encoding"]?.lowercased()
        guard transfer == nil || transfer == "chunked", !(transfer != nil && headers["content-length"] != nil),
              headers["content-encoding"] == nil || headers["content-encoding"] == "identity" else { throw MacFipsError.malformed }
        let length = headers["content-length"].flatMap(Int.init)
        if let raw = headers["content-length"] { guard let length, length >= 0, String(length) == raw else { throw MacFipsError.malformed } }
        guard let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: String(status[0]), headerFields: headers) else { throw MacFipsError.malformed }
        return FipsHTTPHead(response: response, chunked: transfer != nil, length: length)
    }
}

final class FipsBodyReader: @unchecked Sendable {
    private let readBytes: @Sendable () throws -> Data?
    private let closeSocket: @Sendable () -> Void
    private let validate: @Sendable () throws -> Void
    private let readLock = NSLock()
    var buffer: Data
    let chunked: Bool
    var remaining: Int?
    var chunkRemaining = 0
    var needsCRLF = false
    var ended = false
    fileprivate convenience init(socket: FipsSocket, initial: Data, head: FipsHTTPHead, method: String) {
        self.init(initial: initial, head: head, method: method, read: { try socket.read() }, close: { socket.close() }, validate: { try socket.check() })
    }
    init(initial: Data, head: FipsHTTPHead, method: String,
         read: @escaping @Sendable () throws -> Data?, close: @escaping @Sendable () -> Void = {}, validate: @escaping @Sendable () throws -> Void = {}) {
        self.readBytes = read; self.closeSocket = close; self.validate = validate
        self.buffer = initial; self.chunked = head.chunked
        self.remaining = method == "HEAD" || [204, 304].contains(head.response.statusCode) ? 0 : head.length
    }
    deinit { closeSocket() }
    private func fill(_ count: Int) throws {
        while buffer.count < count { guard let bytes = try readBytes() else { throw MacFipsError.malformed }; buffer.append(bytes) }
    }
    private func consume(_ count: Int) -> Data { let data = Data(buffer.prefix(count)); buffer.removeFirst(count); return data }
    func next() throws -> Data? { try readLock.withLock { try nextLocked() } }
    private func nextLocked() throws -> Data? {
        if !ended { try validate() }
        if ended || remaining == 0 { ended = true; closeSocket(); return nil }
        if chunked {
            if needsCRLF { try fill(2); guard consume(2) == Data("\r\n".utf8) else { throw MacFipsError.malformed }; needsCRLF = false }
            if chunkRemaining == 0 {
                let marker = Data("\r\n".utf8)
                while buffer.range(of: marker) == nil { guard buffer.count < 4096, let bytes = try readBytes() else { throw MacFipsError.malformed }; buffer.append(bytes) }
                let end = buffer.distance(from: buffer.startIndex, to: buffer.range(of: marker)!.lowerBound)
                let line = String(decoding: consume(end), as: UTF8.self); _ = consume(2)
                let size = line.split(separator: ";", omittingEmptySubsequences: false)[0]
                guard !size.isEmpty, size.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }), let length = Int(size, radix: 16), length <= 140 * 1024 * 1024 else { throw MacFipsError.malformed }
                if length == 0 { ended = true; closeSocket(); return nil }
                chunkRemaining = length
            }
            if buffer.isEmpty { try fill(1) }
            let value = consume(min(buffer.count, chunkRemaining)); chunkRemaining -= value.count
            needsCRLF = chunkRemaining == 0
            return value
        }
        if buffer.isEmpty {
            guard let bytes = try readBytes() else {
                guard remaining == nil else { throw MacFipsError.malformed }
                ended = true; closeSocket(); return nil
            }
            buffer = bytes
        }
        let value = consume(min(buffer.count, remaining ?? buffer.count))
        if let left = remaining { remaining = left - value.count }
        return value
    }
}
#endif
