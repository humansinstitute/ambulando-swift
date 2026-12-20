import Foundation
#if os(macOS)
import PrivateHTTP
#else
import zlib

private func site_inflate(_ dest: UnsafeMutableRawPointer?, _ size: UInt32,
                          _ source: UnsafeRawPointer?, _ length: UInt32) -> Int {
    var stream = z_stream()
    stream.next_in = UnsafeMutablePointer(mutating: source?.assumingMemoryBound(to: UInt8.self))
    stream.avail_in = length
    stream.next_out = dest?.assumingMemoryBound(to: UInt8.self)
    stream.avail_out = size
    guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return 0 }
    defer { inflateEnd(&stream) }
    return inflate(&stream, Z_FINISH) == Z_STREAM_END && stream.total_out == size && stream.total_in == length ? 1 : 0
}
#endif

struct SiteManifest: Codable, Equatable, Sendable {
    let version: Int
    let name: String
    let alias: String
    let origins: [String]
    var label: String { String(alias.dropLast(10)) }
    static let legacy = Self(version: 1, name: "Muster", alias: "muster.ambulando", origins: [])

    static func origin(_ value: String) -> String? {
        guard value.utf8.count <= 8192, value.hasPrefix("https://"),
              let url = URL(string: value, encodingInvalidCharacters: false),
              let host = url.host, host.count <= 253, host.contains("."),
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                  $0.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/) != nil
              }), url.user == nil, url.password == nil, url.fragment == nil,
              (1...65535).contains(url.port ?? 443) else { return nil }
        let origin = "https://" + host + (url.port.map { ":\($0)" } ?? "")
        return value == origin || value.hasPrefix(origin + "/") ? origin : nil
    }

    func permits(_ value: String) -> Bool {
        Self.origin(value).map(origins.contains) == true
    }

    var valid: Bool {
        version == 1 && name.wholeMatch(of: /[\p{L}\p{N}][\p{L}\p{N} ._()-]{0,63}/) != nil &&
        alias.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]{0,11}[a-z0-9])?\.ambulando/) != nil &&
        origins.count <= 16 && Set(origins).count == origins.count &&
        origins.allSatisfy { Self.origin($0) == $0 }
    }
}

struct PrivatePackage: Sendable {
    let manifest: SiteManifest
    let html: String
    private(set) var iconPNG: Data? = nil
    let digest: String

    init(_ data: Data) throws {
        let invalid = CocoaError(.fileReadCorruptFile)
        digest = MusterRelease.hash(data)
        if digest == MusterRelease.digest {
            manifest = .legacy
            html = try MusterRelease.page(data)
            return
        }
        // A deliberately small ZIP subset. Both directories must describe the
        // same two contiguous members. No filesystem extraction or path lookup.
        func number(_ offset: Int, _ width: Int = 2) throws -> Int {
            guard offset >= 0, offset + width <= data.count else { throw invalid }
            return data[offset..<(offset + width)].reversed().reduce(0) { $0 * 256 + Int($1) }
        }
        let end = data.count - 22
        guard data.count <= 8_388_608, try number(end, 4) == 0x06054b50,
              try number(end + 4, 4) == 0, try number(end + 8, 4) == 0x20002,
              try number(end + 20) == 0 else { throw invalid }
        var cursor = try number(end + 16, 4)
        let directory = cursor
        guard try number(end + 12, 4) + cursor == end else { throw invalid }
        var entries: [String: Data] = [:]
        var ranges: [Range<Int>] = []
        for _ in 0..<2 {
            let local = try number(cursor + 42, 4)
            let length = try number(cursor + 28)
            let size = try number(cursor + 24, 4)
            let compressed = try number(cursor + 20, 4)
            let method = try number(cursor + 10)
            let start = try local + 30 + length + number(local + 28)
            let stop = start + compressed
            let descriptor = try number(cursor + 8) & 8 != 0
            let next = stop + (descriptor ? 16 : 0)
            guard try number(cursor, 4) == 0x02014b50, try number(local, 4) == 0x04034b50,
                  try number(cursor + 8) & ~0x80e == 0, [0, 8].contains(method),
                  try number(cursor + 34) == 0, next <= directory, cursor + 46 + length <= end,
                  data[(cursor+8)..<(cursor+16)] == data[(local+6)..<(local+14)],
                  try number(local + 26) == length,
                  data[(cursor+46)..<(cursor+46+length)] == data[(local+30)..<(local+30+length)],
                  let name = String(data: data[(cursor+46)..<(cursor+46+length)], encoding: .utf8),
                  ["index.html","nsite.json"].contains(name), entries[name] == nil,
                  (1...(name == "index.html" ? 16_777_216 : 16384)).contains(size) else { throw invalid }
            if descriptor {
                guard try number(stop, 4) == 0x08074b50,
                      data[(stop+4)..<next] == data[(cursor+16)..<(cursor+28)] else { throw invalid }
            }
            for offset in [14, 18, 22] {
                let value = try number(local + offset, 4)
                guard try (descriptor && value == 0) || value == number(cursor + offset + 2, 4) else { throw invalid }
            }
            var bytes = data.subdata(in: start..<stop)
            if method == 8 {
                var result = Data(count: size)
                let ok = result.withUnsafeMutableBytes { dst in
                    bytes.withUnsafeBytes { site_inflate(dst.baseAddress, UInt32(size), $0.baseAddress, UInt32(compressed)) }
                }
                guard ok == 1 else { throw invalid }
                bytes = result
            }
            guard bytes.count == size, try number(cursor + 16, 4) == bytes.withUnsafeBytes({
                Int(crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32(size)))
            }) else { throw invalid }
            entries[name] = bytes
            ranges.append(local..<next)
            cursor += try 46 + length + number(cursor + 30) + number(cursor + 32)
        }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        guard cursor == end, ranges[0].lowerBound == 0, ranges[0].upperBound == ranges[1].lowerBound,
              ranges[1].upperBound == directory, let json = entries["nsite.json"],
              let index = entries["index.html"], let page = String(data: index, encoding: .utf8) else { throw invalid }
        manifest = try JSONDecoder().decode(SiteManifest.self, from: json)
        guard manifest.valid else { throw invalid }
        // Optional display metadata comes from the verified ZIP, never from a remote image URL.
        if let row = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
           let icon = row["icon"] as? String, icon.hasPrefix("data:image/png;base64,"),
           let png = Data(base64Encoded: String(icon.dropFirst("data:image/png;base64,".count))),
           png.count >= 24, png.starts(with: [137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82]),
           [16,20].allSatisfy({ start in
               (1...1024).contains(png[start..<start+4].reduce(0) { $0 * 256 + Int($1) })
           }) { iconPNG = png }
        html = page
    }
}
