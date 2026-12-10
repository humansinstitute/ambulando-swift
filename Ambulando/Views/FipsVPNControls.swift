#if os(iOS)
import SwiftUI

struct FipsVPNControls: View {
    let vpn: IPhoneFipsVPN
    @State private var confirmStart = false

    var body: some View {
        LabeledContent("FIPS VPN", value: vpn.statusText)
            .accessibilityIdentifier("fips.status")
            .task { await vpn.refresh() }
        if let error = vpn.error {
            Text(error).font(.amb(.footnote)).foregroundStyle(Amb.destructive)
        }
        if vpn.canStop {
            Button("Stop FIPS") { Task { await vpn.stop() } }
                .accessibilityIdentifier("fips.stop")
                .disabled(vpn.busy)
        } else {
            Button("Start FIPS") { confirmStart = true }
                .accessibilityIdentifier("fips.start")
                .disabled(vpn.busy || vpn.status == .disconnecting)
                .confirmationDialog("Start Ambulando FIPS?", isPresented: $confirmStart, titleVisibility: .visible) {
                    Button("Start FIPS") { Task { await vpn.start() } }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("iOS may disconnect another active VPN. Ambulando FIPS routes mesh traffic and .fips DNS.")
                }
        }
    }
}
#endif
