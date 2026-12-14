import Foundation
import Observation

struct PicoUSD: Decodable, Sendable {
    let usd: Decimal

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        let digits = raw.dropFirst(raw.hasPrefix("-") ? 1 : 0)
        guard (1...38).contains(digits.count), digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ledger amount")
        }
        usd = value / 1_000_000_000_000
    }

    static func display(_ value: Decimal) -> String {
        value.formatted(.currency(code: "USD").precision(.fractionLength(2...12)))
    }

    var label: String { Self.display(usd) }
}

struct MacUsageReport: Decodable, Sendable {
    struct Bucket: Decodable, Sendable {
        let key: String
        let spend: PicoUSD
        let tokens: Int?
    }

    struct Entry: Decodable, Identifiable, Sendable {
        let id, at, kind: String
        let delta: PicoUSD
        let agent, model: String?
        let tokens: Int?
    }

    struct Owner: Decodable, Sendable { let kind, npub: String }
    let owner: Owner
    let unlimited: Bool?
    let trial, available, held, monthly, purchased, adopted, debt: PicoUSD
    let daily, monthlySpend, agents, models: [Bucket]
    let history: [Entry]
    let nextBefore: String?

    static func decode(_ data: Data, owner: String) throws -> Self {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let report = try decoder.decode(Self.self, from: data)
        guard report.owner.kind == "person", report.owner.npub == owner else {
            throw URLError(.userAuthenticationRequired)
        }
        if let cursor = report.nextBefore {
            guard !cursor.isEmpty, cursor.utf8.allSatisfy({ (48...57).contains($0) }) else {
                throw URLError(.cannotParseResponse)
            }
        }
        return report
    }

    var total: Decimal { daily.reduce(0) { $0 + $1.spend.usd } }
    var reconciled: Bool {
        [monthlySpend, agents, models].allSatisfy { rows in
            rows.reduce(Decimal.zero) { $0 + $1.spend.usd } == total
        }
    }
}

// Each sheet owns one in-memory report. A page replaces the previous snapshot,
// including the all-time aggregates that the service repeats on every page.
@MainActor @Observable
final class MacUsagePages {
    private(set) var report: MacUsageReport?
    private(set) var cursors: [String] = []
    private(set) var failed = false
    private(set) var loading = false
    private var generation = 0
    private var scope: String?

    func load(scope: String, path: [String],
              fetch: (String?) async throws -> MacUsageReport) async {
        if self.scope != scope {
            self.scope = scope
            report = nil
            cursors = []
            guard path.isEmpty else {
                generation += 1
                loading = false
                failed = true
                return
            }
        }
        generation += 1
        let ticket = generation
        loading = true
        failed = false
        defer { if ticket == generation { loading = false } }
        do {
            let result = try await fetch(path.last)
            try Task.checkCancellation()
            guard ticket == generation else { return }
            if let next = result.nextBefore, path.contains(next) { throw URLError(.badServerResponse) }
            report = result
            cursors = path
        } catch {
            if ticket == generation && !Task.isCancelled { failed = true }
        }
    }
}
