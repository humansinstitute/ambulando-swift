import AmbulandoCore
import Charts
import SwiftUI

struct MacUsageSettings: View {
    @Environment(AppModel.self) private var model
    @State private var showing = false

    var body: some View {
        Section("Account") {
            Button { showing = true } label: {
                Label("AI Usage & Billing", systemImage: "chart.bar")
            }
            .disabled(model.agentAccount == nil || model.selectedWorkspaceBoundary == nil)
            .sheet(isPresented: $showing) {
                if model.agentAccount != nil, let scope = model.selectedWorkspaceBoundary,
                   scope.signerNpub == model.identity.npub, let sync = model.sync {
                    MacUsageSheet(scope: scope, client: MacUsageClient(
                        signer: sync.identity, owner: scope.signerNpub, transport: URLSessionTransport(timeout: 20)))
                        .id(scope)
                } else {
                    Text("Unlock and select your account to view usage.").padding()
                    Button("Done") { showing = false }.padding()
                }
            }
        }
    }
}

private struct MacUsageSheet: View {
    let scope: WorkspaceBoundary
    let client: MacUsageClient
    @Environment(\.dismiss) private var dismiss
    @State private var pages = MacUsagePages()
    @State private var request = UUID()
    @State private var path: [String] = []
    @State private var monthly = false

    private func load(_ destination: [String]) {
        path = destination
        request = UUID()
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading) {
                    Text("AI Usage & Billing").font(.title2.bold())
                    Text("Personal account · \(shortNpub(client.owner)) · USD").foregroundStyle(.secondary)
                        .help(client.owner)
                }
                Spacer()
                if pages.loading { ProgressView().controlSize(.small) }
                Button("Refresh") { load([]) }.disabled(pages.loading)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if pages.failed {
                HStack {
                    Text(pages.report == nil ? "Usage unavailable." : "Update failed. Showing previous figures.")
                    Button("Retry") { load(path) }
                }
            }
            if let report = pages.report {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        balances(report)
                        spend(report)
                        breakdown("Agents", report.agents)
                        breakdown("Models", report.models)
                        history(report)
                    }.padding(.trailing, 8)
                }
            } else {
                Spacer()
            }
        }
        .padding(20)
        .frame(width: 620, height: 630)
        .task(id: request) {
            await pages.load(scope: scope.id, path: path) { try await client.page(before: $0) }
        }
    }

    private func balances(_ report: MacUsageReport) -> some View {
        GroupBox("Credit") {
            VStack {
                LabeledContent("Available", value: report.unlimited == true ? "Unlimited" : report.available.label).font(.headline)
                LabeledContent("Held", value: report.held.label)
                LabeledContent("Monthly credit", value: report.monthly.label)
                LabeledContent("Purchased credit", value: report.purchased.label)
                LabeledContent("Trial credit", value: report.trial.label)
                LabeledContent("Adopted credit", value: report.adopted.label)
                LabeledContent("Debt", value: report.debt.label)
            }.monospacedDigit().padding(6)
        }
    }

    private func spend(_ report: MacUsageReport) -> some View {
        let rows = (monthly ? report.monthlySpend : report.daily).sorted { $0.key < $1.key }
        return VStack(alignment: .leading) {
            HStack {
                Text("Settled spend · all time").font(.headline)
                Spacer()
                if report.reconciled { Text(PicoUSD.display(report.total)).monospacedDigit() }
            }
            if !report.reconciled {
                Text("Totals differ across breakdowns. Combined spend unavailable.").foregroundStyle(.orange)
            }
            Picker("UTC", selection: $monthly) {
                Text("Daily").tag(false)
                Text("Monthly").tag(true)
            }.pickerStyle(.segmented)
            if rows.isEmpty {
                Text("No settled spend in this period.").foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal) {
                    Chart(rows, id: \.key) { row in
                        BarMark(x: .value("UTC", row.key),
                                y: .value("USD", NSDecimalNumber(decimal: row.spend.usd).doubleValue))
                        .accessibilityValue(row.spend.label)
                        .annotation(position: .top) { Text(row.spend.label).font(.caption2) }
                    }
                    .chartYAxis(.hidden)
                    .frame(width: max(540, CGFloat(rows.count) * 130), height: 155)
                    .padding(.top, 20)
                }.defaultScrollAnchor(.trailing)
            }
        }
    }

    private func breakdown(_ title: String, _ rows: [MacUsageReport.Bucket]) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.headline)
            if rows.isEmpty { Text("No usage recorded.").foregroundStyle(.secondary) }
            ForEach(rows, id: \.key) { row in
                HStack {
                    Text(row.key.isEmpty ? "Unavailable" : shortNpubIfNeeded(row.key)).help(row.key)
                    Spacer()
                    tokens(row.tokens)
                    Text(row.spend.label).monospacedDigit()
                }
            }
        }
    }

    private func shortNpubIfNeeded(_ value: String) -> String {
        value.hasPrefix("npub1") ? shortNpub(value) : value
    }

    private func tokens(_ count: Int?) -> some View {
        Text(count.map { "\($0.formatted()) tokens" } ?? "Tokens unavailable").foregroundStyle(.secondary)
    }

    private func history(_ report: MacUsageReport) -> some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            Text("Charges & adjustments · UTC").font(.headline)
            if report.history.isEmpty { Text("No transactions recorded.").foregroundStyle(.secondary) }
            ForEach(report.history) { entry in
                Divider()
                HStack {
                    Text(entry.kind.capitalized)
                    Text(entry.at.replacingOccurrences(of: "T", with: " ")).foregroundStyle(.secondary)
                    Spacer()
                    Text((entry.delta.usd > 0 ? "+" : "") + entry.delta.label).monospacedDigit()
                }
                HStack {
                    Text(entry.agent.map(shortNpub) ?? "Agent unavailable").help(entry.agent ?? "")
                    Text(entry.model ?? "Model unavailable")
                    Spacer()
                    tokens(entry.tokens)
                }.font(.caption)
            }
            HStack {
                Button("Newer") { load(Array(pages.cursors.dropLast())) }.disabled(pages.cursors.isEmpty)
                Text("Page \(pages.cursors.count + 1)")
                Button("Older") {
                    if let next = report.nextBefore { load(pages.cursors + [next]) }
                }.disabled(report.nextBefore == nil)
            }.disabled(pages.loading)
        }
    }
}
