import SwiftUI

/// Add a workspace: first-run Connect and the "Add a workspace" sheet share this one flow.
/// Grandparent Chat keeps its separate HTTPS-only setup.
struct ConnectView: View {
    var onOpened: (() -> Void)? = nil
    var body: some View {
        if Product.isGrandparentChat { GrandparentConnectView() } else { AddWorkspaceView(onOpened: onOpened) }
    }
}
