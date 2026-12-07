#if os(macOS)
import Foundation

/// A shareable account of a failed FIPS attempt built only from what Ambulando itself can observe:
/// its own grant for the exact endpoint, the system's mesh interface candidates and the error it received.
/// It contains no keys, no local mesh address and no content. FIPS daemon status, logs and peer tables
/// belong to the separate system service and are not readable here; the report says so.
public enum MacFipsReport {
    public struct Interfaces: Equatable, Sendable {
        public let names: [String]
        public let failure: String?
    }

    public static func interfaces() -> Interfaces {
        do { return Interfaces(names: try FipsInterface.candidates().map { "\($0.name) (index \($0.index))" }, failure: nil) }
        catch { return Interfaces(names: [], failure: error.localizedDescription) }
    }

    public static func make(origin: TowerOrigin, approved: Bool, stage: String, error: Error?, build: String,
                            interfaces: Interfaces = interfaces(), now: Date = Date(),
                            osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString) -> String {
        var lines = ["Ambulando FIPS report", "Installed build: \(build)", "macOS: \(osVersion)",
                     "Time (UTC): \(ISO8601DateFormatter().string(from: now))", "Failed step: \(stage)", "Peer endpoint: \(origin.description)",
                     "Endpoint approved for this unlocked session: \(approved ? "yes" : "no")"]
        switch interfaces.names.count {
        case 0: lines.append("Mesh interface: none found with a /128 fd00::/8 address" + (interfaces.failure.map { " (\($0))" } ?? ""))
        case 1: lines.append("Mesh interface: \(interfaces.names[0])")
        default: lines.append("Mesh interface: ambiguous, \(interfaces.names.count) candidates (\(interfaces.names.joined(separator: ", "))); Ambulando requires exactly one")
        }
        if let error {
            lines.append("Error: \(error is MacFipsError ? "MacFipsError " : "")\(error.localizedDescription)")
        } else { lines.append("Error: none recorded") }
        lines.append("Fallback: none. Ambulando never switched to another route.")
        lines.append("Not available to Ambulando: FIPS daemon status, daemon logs, peer or session tables and configuration. Collect those from the FIPS installation itself.")
        return lines.joined(separator: "\n")
    }
}
#endif
