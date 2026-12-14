// Run with scripts/check-mac-usage.sh after a Mac Debug build.
import Foundation

@main
struct MacUsageCheck {
    static func sample(owner: String = "A", expected: String = "A", empty: Bool = false,
                       next: String = "null", unlimited: Bool = false, modelSpend: String = "123") throws -> MacUsageReport {
        let bucket = #"{"key":"2026-12-12","spend":"123","tokens":null}"#
        let row = empty ? "" : bucket
        let models = row.replacingOccurrences(of: "123", with: modelSpend)
        let charge = #"{"id":"99","at":"2026-12-12T12:00:00.123Z","kind":"charge","delta":"-123","tokens":null}"#
        let adjustment = #"{"id":"98","at":"2026-12-11T12:00:00Z","kind":"adjustment","delta":"5"}"#
        let history = empty ? "" : (next == "null" ? adjustment : charge)
        let json = """
        {"owner":{"kind":"person","npub":"\(owner)"},"trial":"0","available":"0","held":"0","monthly":"0","purchased":"0","adopted":"0","debt":"0",
         "daily":[\(row)],"monthly_spend":[\(row)],"agents":[\(row)],"models":[\(models)],
         "history":[\(history)],"next_before":\(next),"unlimited":\(unlimited),"unknown":true}
        """
        return try MacUsageReport.decode(Data(json.utf8), owner: expected)
    }

    @MainActor static func main() async throws {
        let first = try sample(next: #""99""#)
        let last = try sample()
        let admin = try sample(unlimited: true)
        precondition(admin.unlimited == true && last.unlimited == false)
        let empty = try sample(owner: "B", expected: "B", empty: true)
        precondition((try? sample(owner: "B")) == nil)
        precondition((try? sample(owner: "B", empty: true)) == nil)
        let mismatch = try sample(modelSpend: "124")
        precondition(first.reconciled && !mismatch.reconciled && empty.reconciled)
        precondition(first.history.first?.delta.usd == -first.total && first.agents.first?.tokens == nil)
        precondition(first.total * 1_000_000_000_000 == 123 && first.history[0].delta.label.contains("123"))
        precondition((try? sample(next: #""bad""#)) == nil && (try? sample(modelSpend: "1.5")) == nil)

        let pages = MacUsagePages()
        await pages.load(scope: "A", path: []) { cursor in
            precondition(cursor == nil && pages.loading)
            return first
        }
        let path = [pages.report!.nextBefore!]
        await pages.load(scope: "A", path: path) { _ in throw URLError(.notConnectedToInternet) }
        precondition(pages.failed && pages.cursors.isEmpty && pages.report?.history.first?.id == "99")
        await pages.load(scope: "A", path: path) { cursor in
            precondition(cursor == "99")
            return last
        }
        precondition(!pages.failed && pages.report?.history.first?.delta.usd == Decimal(5) / 1_000_000_000_000)
        precondition(pages.report?.nextBefore == nil && pages.report?.total == first.total)
        await pages.load(scope: "A", path: []) { _ in first }
        precondition(pages.cursors.isEmpty && pages.report?.nextBefore == "99")
        // A finishes after B. Neither a failed switch nor a late result can reveal A.
        await pages.load(scope: "A", path: path) { _ in
            await pages.load(scope: "B", path: []) { _ in
                precondition(pages.report == nil)
                throw URLError(.badServerResponse)
            }
            precondition(pages.report == nil && pages.failed)
            await pages.load(scope: "B", path: []) { _ in empty }
            return last
        }
        precondition(!pages.loading && !pages.failed && pages.report?.history.isEmpty == true)
        print("PASS usage reconciliation, exact USD, pagination, retry, refresh, switch, late response and empty account")
    }
}
