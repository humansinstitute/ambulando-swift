import SwiftUI

/// The single top row every napplet host shows: what it is, a busy indicator, one ⋯ menu for secondary actions
/// (plus "Pop out" on Mac, where a pane can move into its own window) and Close.
struct NappletTopRow<Items: View>: View {
    #if os(macOS)
    @Environment(\.macArtefactSession) private var macSession
    #endif
    let label: String
    var systemImage = "lock.shield"
    var busy = false
    var menuDisabled = false
    var menuId = "napplet.menu"
    var closeId = "napplet.close"
    var closeDisabled = false
    var close: (() -> Void)?
    @ViewBuilder let items: () -> Items

    var body: some View {
        HStack(spacing: 8) {
            Label(label, systemImage: systemImage).font(.amb(.caption)).lineLimit(1)
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            Menu {
                items()
                #if os(macOS)
                if let macSession, !macSession.detached {
                    Divider()
                    Button("Pop out") { Task { await macSession.show() } }
                        .disabled(!macSession.active || macSession.busy || !macSession.canDetach)
                        .accessibilityIdentifier("napplet.popout")
                }
                #endif
            } label: { Label("More", systemImage: "ellipsis.circle").labelStyle(.iconOnly) }
                .menuStyle(.borderlessButton).fixedSize()
                .disabled(menuDisabled).accessibilityLabel("App menu").accessibilityIdentifier(menuId)
            if let close { Button("Close", action: close).disabled(closeDisabled).accessibilityIdentifier(closeId) }
        }.padding(8)
    }
}
