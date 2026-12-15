import Foundation

/// The diagnostic schema is deliberately closed. No arbitrary process, job, or network
/// strings can enter the share sheet, even if the helper log contains sensitive text.
struct ManagedTurnMetrics: Codable, Sendable {
    enum Stop: String, Codable, Sendable {
        case call_limit, tool_limit, tool_loop, tool_failures

        var message: String {
            switch self {
            case .call_limit: "The model call limit was reached. Narrow the task or adjust the limit under Managed Tinfoil."
            case .tool_limit: "The tool limit was reached. Split the task into smaller steps."
            case .tool_loop: "The same tool request kept repeating. Check the partial work before continuing with different instructions."
            case .tool_failures: "Three tool requests failed in a row. Check the working folder and permissions before continuing."
            }
        }
    }
    let calls, limit, tools, retries: Int
    let tokens: Int?
    let stop: Stop?

    var summary: String {
        let count = tokens.map(String.init) ?? "unknown"
        return "Model calls \(calls)/\(limit), reported tokens \(count), tool requests \(tools), retries \(retries)."
    }
}

struct RuntimeEvent: Codable, Sendable {
    enum Stage: String, Codable, Sendable {
        case job, shell, setup, attestation, inference, response
    }
    enum Reason: String, Codable, Sendable {
        case login_shell, login_fallback, limited_environment, node_runtime
        case started, turn_summary, completed, failed, cancelled, timeout, worker_idle_timeout, permission, sandbox, unavailable
        case managed_attestation_failed, managed_transport_failed, managed_tinfoil_unconfigured
        case network, dns, tls, disconnected, signing, invalid_request, http, invalid_response
        case insufficient_credit, account_debt, grant_expired, grant_revoked, invalid_grant, unauthorized, rate_limited
        case model_mismatch, verification, missing_nonce, authentication, interrupted, missing_headers
    }

    let stage: Stage
    let reason: Reason
    var http: Int? = nil
    var exit: Int32? = nil
    var provider: ProviderMode? = nil
    var cli: BYOCLIKind? = nil

    enum ClaudeFrame: String, Codable, Sendable { case assistant, error, result }
    var frame: ClaudeFrame? = nil
    var pairedNode: Bool? = nil
    var customConfig: Bool? = nil
    var metrics: ManagedTurnMetrics? = nil

    var detail: String {
        if let metrics { return metrics.summary + (metrics.stop.map { " " + $0.message } ?? "") }
        let status = http.flatMap { (100...599).contains($0) ? " HTTP \($0)" : nil } ?? ""
        return "\(stage.rawValue)\(status) · \(reason.rawValue.replacingOccurrences(of: "_", with: " "))"
    }

    var managedMessage: String {
        let operation = switch stage {
        case .attestation: "router attestation"
        case .inference: "the model request"
        case .response: "response processing"
        default: "setup"
        }
        let explanation = switch reason {
        case .dns: "DNS lookup failed"
        case .tls: "TLS verification failed"
        case .network: "network connection failed"
        case .disconnected: "network connection lost"
        case .timeout: "request timed out"
        case .verification: "verification failed"
        case .signing: "request signing failed"
        case .authentication: "response authentication failed"
        case .missing_nonce: "missing encrypted response nonce"
        case .managed_tinfoil_unconfigured: "relay or grant is missing"
        case .managed_transport_failed: "transport failed"
        case .http: "the relay returned an error"
        case .insufficient_credit: "the account has insufficient credit"
        case .account_debt: "the account has an outstanding balance"
        case .grant_expired: "the grant expired"
        case .grant_revoked: "the grant was revoked"
        case .invalid_grant: "the grant is invalid"
        case .unauthorized: "authorization failed"
        case .rate_limited: "the rate limit was reached"
        case .invalid_request: "the request was invalid"
        case .invalid_response: "the response was invalid"
        case .model_mismatch: "the configured model did not match"
        case .missing_headers: "required encryption headers were missing"
        case .interrupted: "the encrypted stream was interrupted"
        case .unavailable: "the request journal was unavailable"
        default: "the operation could not complete"
        }
        let status = http.flatMap { (100...599).contains($0) ? " (HTTP \($0))" : nil } ?? ""
        let next: String
        switch reason {
        case .account_debt:
            next = " Check the outstanding balance under Managed Tinfoil before retrying."
        case .insufficient_credit:
            next = " Check relay and balance under Managed Tinfoil or choose a model with a lower minimum."
        case .grant_expired, .grant_revoked, .invalid_grant:
            next = " Check this agent’s spending grant under Managed Tinfoil."
        case .network, .dns, .disconnected, .timeout, .interrupted, .managed_transport_failed, .missing_nonce, .authentication, .invalid_response:
            next = " Check the connection and any partial work before retrying. The relay may already have received the request."
        default: next = ""
        }
        return "Managed inference failed during \(operation) because \(explanation)\(status)." + next
    }

    static func transport(_ error: Error) -> Reason {
        guard let url = error as? URLError else { return .managed_transport_failed }
        switch url.code {
        case .timedOut: return .timeout
        case .dnsLookupFailed, .cannotFindHost: return .dns
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid: return .tls
        case .networkConnectionLost, .notConnectedToInternet: return .disconnected
        case .cancelled: return .cancelled
        default: return .network
        }
    }

    static func relay(_ code: String?) -> Reason {
        switch code.flatMap(Reason.init(rawValue:)) {
        case let reason? where [Reason.insufficient_credit, .account_debt, .grant_expired, .grant_revoked,
                                .invalid_grant, .unauthorized, .rate_limited].contains(reason): return reason
        default: return .http
        }
    }
}

public struct RuntimeDiagnostics: Codable, Sendable {
    struct Entry: Codable, Sendable {
        let time: Date
        let event: RuntimeEvent
    }
    let provider: ProviderMode
    let cli: BYOCLIKind?
    let connection: ConnectionLifecycleState
    let active: Bool
    let piAvailable: Bool
    let helperBuild: Int?
    let events: [Entry]

    public var text: String {
        var lines = ["helper=\(helperBuild.map(String.init) ?? "unknown") provider=\(cli?.rawValue ?? provider.rawValue) connection=\(connection.rawValue) active=\(active) piAvailable=\(piAvailable)"]
        for row in events.prefix(12) {
            let event = row.event
            let runner = event.cli?.rawValue ?? event.provider?.rawValue ?? ""
            let exit = event.exit.map { " exit=\($0)" } ?? ""
            let config = event.customConfig.map { " customConfig=\($0)" } ?? ""
            let frame = event.frame.map { " frame=\($0.rawValue)" } ?? ""
            let node = event.pairedNode.map { " pairedNode=\($0)" } ?? ""
            lines.append("  \(row.time.ISO8601Format()) \(runner) \(event.detail)\(exit)\(config)\(node)\(frame)")
        }
        return lines.joined(separator: "\n")
    }
}

extension LocalAgentDatabase {
    func recordRuntime(_ event: RuntimeEvent) {
        guard let data = try? JSONEncoder().encode(event) else { return }
        log("info", category: "runtime.v1", String(decoding: data, as: UTF8.self))
    }
}
