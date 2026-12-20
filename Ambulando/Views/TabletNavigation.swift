import SwiftUI

#if os(iOS)
/// Window-local presentation state, shared with the retained section hosts. Domain navigation and drafts stay
/// in AppModel; resizing never creates a second workspace shell or replaces a section host.
@Observable
final class TabletNavigation {
    var available = false
    var collapsed = false
    var visible: Bool { available && !collapsed }
}

extension EnvironmentValues {
    @Entry var tabletNavigation: TabletNavigation? = nil
}

/// A simulator-only compact-window harness for repeatable multitasking layout checks. It requires explicit sample
/// data mode, is visibly labelled, and cannot affect a Release/device installation.
struct TabletFixtureWindow: ViewModifier {
    func body(content: Content) -> some View {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoUITestFixture"),
           ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureCompactWindow") {
            content
                .safeAreaInset(edge: .top, spacing: 0) {
                    Text("Sample compact window · 420 pt")
                        .font(.amb(.caption)).foregroundStyle(Amb.warning)
                        .frame(maxWidth: .infinity).padding(6).background(Amb.warningBackground)
                }
                .frame(width: 420)
                .environment(\.horizontalSizeClass, .compact)
                .frame(maxWidth: .infinity)
        } else {
            content
        }
        #else
        content
        #endif
    }
}
#endif

extension View {
    /// A readable iPad content column; iPhone and Mac keep their existing layout. The surrounding pane still fills
    /// the window, with navigation and list/board surfaces using their own available width.
    @ViewBuilder func tabletReadingWidth(_ width: CGFloat = 860) -> some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad {
            frame(maxWidth: width).frame(maxWidth: .infinity)
        } else {
            self
        }
        #else
        self
        #endif
    }
}
