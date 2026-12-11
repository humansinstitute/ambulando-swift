#if DEBUG
import AppKit

/// `-AmbulandoMacLocalAgentBundleCheck`: prints which local agent pieces this built app contains, then quits (opens no window,
/// touches no identity or data). With `-AmbulandoMacLocalAgentLaunch` it also runs the real launch path against the helper.
@MainActor
enum MacLocalAgentBundleCheck {
    static func runIfRequested() -> Bool {
        guard ProcessInfo.processInfo.arguments.contains("-AmbulandoMacLocalAgentBundleCheck") else { return false }
        let missing = MacLocalAgentBridge.missingBundlePieces()
        print("LOCAL_AGENT_BUNDLE missing=\(missing.isEmpty ? "none" : missing.joined(separator: ","))")
        fflush(stdout)
        // `-AmbulandoMacLocalAgentLaunch`: run the real bridge path (launch the helper through LaunchServices, read its state over the
        // loopback endpoint), print the result, then stop and quit the helper and remove it as a login item.
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacLocalAgentLaunch"), missing.isEmpty {
            Task { @MainActor in
                let bridge = MacLocalAgentBridge()
                await bridge.turnOn()
                let health = bridge.state?.health
                let expectedPath = MacLocalAgentBridge.helperAppURL.resolvingSymlinksInPath().path
                let matchedPath = bridge.connectedHelperBundlePath == expectedPath
                print("LOCAL_AGENT_LAUNCH reachability=\(bridge.reachability) loginItem=\(bridge.loginItem?.rawValue ?? "nil") connection=\(health?.connectionState.rawValue ?? "nil") pi=\(health?.piDurableVersion ?? "nil") node=\(health?.nodeVersion ?? "nil") agents=\(bridge.agents.count) helperPathMatch=\(matchedPath) helperPath=\(bridge.connectedHelperBundlePath ?? "nil") error=\(bridge.lastError ?? "none") notice=\(bridge.notice ?? "none")")
                fflush(stdout)
                let ok = health != nil && bridge.state?.piRuntimeAvailable == true && matchedPath
                await bridge.removeHelper()
                print("LOCAL_AGENT_LAUNCH removed reachability=\(bridge.reachability)"); fflush(stdout)
                exit(bridge.state == nil && ok ? 0 : 1)
            }
            return true
        }
        exit(missing.isEmpty ? 0 : 1)
    }
}
#endif
