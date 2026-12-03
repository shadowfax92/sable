import Foundation

/// Safe protocol diagnostics retain classification, status and request correlation
/// without retaining the server's free-form message, request body or credentials.
public struct GenerationFailure: Error, Equatable, Sendable, LocalizedError {
    public enum BodyShape: String, Sendable { case structured, detail, unknown }
    public let provider: GenerationProvider
    /// Actual admission status; a late SSE failure still has HTTP 200.
    public let status: Int?
    /// Provider machine code, including OpenRouter numeric error codes as strings
    /// and OpenCode's error type, which is where that API puts its code.
    public let code: String?
    public let parameter: String?
    public let requestID: String?
    public let bodyShape: BodyShape
    /// The model slug the failed request carried, stamped by the exchange that
    /// sent it. For an automatic selection this is the slug Sable resolved, which
    /// no setting records, so it is the only durable trace of what was asked for.
    public private(set) var model: String?
    /// Whether the provider's model list showed `model` when Sable looked *after*
    /// an inconclusive rejection. Context for the user only: nil when the list was
    /// not consulted or could not be read. It never blocks or re-routes a request.
    public private(set) var modelListed: Bool?

    init(provider: GenerationProvider, status: Int?, payload: [String: Any], requestID: String?, redacting credential: ConnectionSecret? = nil) {
        self.provider = provider
        self.status = status
        // Responses' standalone error event puts code/param at the top level;
        // admission failures and response.failed nest the same fields in error.
        let error = (payload["error"] as? [String: Any]) ?? (payload["type"] as? String == "error" ? payload : nil)
        bodyShape = error != nil ? .structured : (payload["detail"] != nil ? .detail : .unknown)
        var candidate = error?["code"] as? String ?? (error?["code"] as? NSNumber)?.stringValue
        // OpenCode names the failure in `error.type` ("AuthError") and sends no
        // `code`. Only its nested error object is read: at the top level of a
        // Responses stream `type` is the event name, not a failure code.
        if candidate == nil, provider == .openCode {
            candidate = (payload["error"] as? [String: Any])?["type"] as? String
        }
        code = Self.safeMetadata(candidate, redacting: credential)
        parameter = Self.safeMetadata(error?["param"] as? String, redacting: credential)
        self.requestID = Self.safeMetadata(requestID, redacting: credential)
    }

    /// OpenRouter reports the HTTP-like status of a late stream failure as a
    /// numeric `code`; an admission failure has it as the real HTTP status.
    public var effectiveStatus: Int? { Int(code ?? "") ?? status }

    /// True only when the provider itself identified the model: its error points
    /// at the `model` field or carries the model-not-found code. This is the one
    /// case that justifies sending the user straight to the model setting.
    public var rejectsModel: Bool { parameter == "model" || code == "model_not_found" }

    /// A 400 or 404 whose cause the provider left open: it names no field, and
    /// its code does not already state a cause. The request was refused and the
    /// model may or may not be why, so the failure stays a plain provider
    /// failure and catalog visibility is added as optional context (see
    /// `directRewrite`). Only such a failure may be explained by the model
    /// list; for every other one the provider's own answer stands.
    public var isInconclusiveRejection: Bool {
        !rejectsModel && parameter == nil && (status == 400 || status == 404) && !namesAnotherCause
    }

    /// ChatGPT codes that state a cause which is not the model: the account,
    /// its plan permission, its usage, or the API route. Each has its own
    /// message and recovery, and a model list has nothing to add to it. A code
    /// that leaves the cause open stays out of this set, in particular
    /// `subscription_sharing_unsupported_capability` without a field and
    /// OpenCode's generic `server_error`, which is how it reports a model it
    /// does not serve.
    private var namesAnotherCause: Bool {
        guard let code else { return false }
        return code.hasPrefix("chatpass_v2_")
            || code.hasPrefix("subscription_sharing_usage_")
            || ["subscription_sharing_route_not_supported", "subscription_sharing_invalid_user",
                "subscription_sharing_user_not_eligible", "subscription_sharing_user_unavailable"].contains(code)
    }

    func sending(model: String) -> GenerationFailure {
        var copy = self
        copy.model = model
        return copy
    }

    func noting(modelListed: Bool?) -> GenerationFailure {
        var copy = self
        copy.modelListed = modelListed
        return copy
    }

    public var errorDescription: String? {
        let name = provider.displayName
        if rejectsModel {
            return "\(name) did not accept the model \(model ?? "this request used"). Choose another model."
        }
        switch code {
        case "subscription_sharing_user_not_eligible":
            return "ChatGPT plan usage is unavailable for this account, workspace or policy. Check your account eligibility."
        case "subscription_sharing_usage_limit_exceeded":
            return "Sable's ChatGPT usage limit was reached. Check https://chatgpt.com/settings/usage before trying again."
        case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable":
            return "ChatGPT usage is temporarily unavailable. Your connection is preserved; try again later."
        case "subscription_sharing_unsupported_capability":
            // `param == "model"` returned above. Any other field belongs to the
            // request Sable builds, so a different model would not help.
            if let parameter {
                return "ChatGPT rejected the request option \"\(parameter)\". Changing the model will not help; check for a Sable update."
            }
            // No field was named, so the model is still a candidate. When the
            // list does not show it, say that instead of pointing at Sable:
            // the two would read as contradictory advice.
            if modelListed == false, let model {
                return "ChatGPT rejected an unsupported request option. \(model) is not in ChatGPT's current model list, which may be the cause."
            }
            return "ChatGPT rejected an unsupported request option. Check for a Sable update."
        case "subscription_sharing_route_not_supported":
            return "ChatGPT rejected this API route. Check the integration's Responses endpoint."
        case "subscription_sharing_invalid_user":
            return "ChatGPT could not validate this account. Check the selected account and sign in again if access was revoked."
        case "chatpass_v2_scope_not_authorized", "chatpass_v2_invalid_authorization_context":
            return "ChatGPT plan permission was not accepted. Check the account's grant and the integration configuration."
        default: break
        }
        switch effectiveStatus {
        case 401:
            if provider == .openCode { return "OpenCode rejected the API key. It may be expired or revoked. Save a new key in Settings." }
            return "\(name) rejected authentication. Check the selected account or saved key and permissions."
        case 402: return "\(name) has insufficient credit. Check your balance; no other billing path was used."
        case 403:
            // OpenCode documents exactly two causes for 403 on inference.
            if provider == .openCode {
                return "OpenCode denied this request. The key may lack permission to call models, or the model is free-tier and works only inside OpenCode."
            }
            return "\(name) denied this request. Check account permissions, policy and serving region."
        case 429: return "\(name) is rate limited. Pause requests and check usage before trying again."
        case 503: return "\(name) is temporarily unavailable. Your connection is preserved; try again later."
        default: break
        }
        if isInconclusiveRejection, let status {
            // Say what is known and no more: the provider refused the request,
            // and the list is a hint about the cause rather than a verdict.
            var text = "\(name) rejected this request (HTTP \(status))."
            if modelListed == false, let model {
                text += " \(model) is not in \(name)'s current model list, which may be the cause."
            }
            return text
        }
        return "\(name) could not complete this request. Try again later or check the provider settings."
    }

    /// Recovery text recognizes known codes, while diagnostics retain future
    /// machine fields unchanged within a bounded identifier grammar. Free-form
    /// messages are never retained, and echoed bearer values are removed before
    /// any field can escape through status, reflection, or error descriptions.
    private static func safeMetadata(_ value: String?, redacting credential: ConnectionSecret?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= 256,
              value.utf8.allSatisfy({ byte in
                  (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                      || [45, 46, 47, 91, 93, 95].contains(byte)
              }) else { return nil }
        if let credential, !credential.rawValue.isEmpty, value.contains(credential.rawValue) { return nil }
        if value.hasPrefix("sk-") || value.hasPrefix("oc_sk_"), value.count > 20 { return nil }
        return value
    }
}

extension GenerationError {
    /// A stable identifier for history diagnostics. These strings are persisted,
    /// so a case may be added but an existing name must not change.
    var diagnosticKind: String {
        switch self {
        case .notImplemented: return "notImplemented"
        case .missingCLIContext: return "missingCLIContext"
        case .missingOpenRouterKey: return "missingOpenRouterKey"
        case .missingOpenCodeKey: return "missingOpenCodeKey"
        case .missingOpenCodeModel: return "missingOpenCodeModel"
        case .noModels: return "noModels"
        case .modelUnavailable: return "modelUnavailable"
        case .accountChanged: return "accountChanged"
        case .invalidResponse: return "invalidResponse"
        case .interrupted: return "interrupted"
        case .incomplete: return "incomplete"
        case .refused: return "refused"
        case .emptyOutput: return "emptyOutput"
        case .deadlineExceeded: return "deadlineExceeded"
        case .networkUnavailable: return "networkUnavailable"
        case .responseTooLarge: return "responseTooLarge"
        case .providerFailure: return "providerFailure"
        }
    }
}

extension GenerationError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notImplemented: return "This generation provider is not available yet."
        case .missingCLIContext: return "Advanced CLI generation needs its runtime settings."
        case .missingOpenRouterKey: return "Save an OpenRouter API key in Settings before using OpenRouter."
        case .missingOpenCodeKey: return "Save an OpenCode API key in Settings before using OpenCode."
        case .missingOpenCodeModel: return "Choose an OpenCode model. Sable does not pick one for you."
        case .noModels: return "No text models are available for this provider. Check your account and model access."
        case .modelUnavailable: return "OpenRouter does not list the selected model. Choose a model from its catalog."
        case .accountChanged: return "The ChatGPT account changed during this request. Run the rewrite again."
        case .invalidResponse: return "The provider returned an invalid response. No partial output was delivered."
        case .interrupted: return "The response stream ended before completion. Run the rewrite again."
        case .incomplete: return "The provider did not finish the rewrite. No partial output was delivered."
        case .refused: return "The provider declined this rewrite. No partial output was delivered."
        case .emptyOutput: return "The provider completed without text. No output was delivered."
        case .deadlineExceeded: return "The rewrite timed out. Try a shorter selection or increase the timeout."
        case .networkUnavailable: return "The provider connection failed. Check your network and try again."
        case .responseTooLarge: return "The provider response exceeded Sable's size limit. Try a shorter selection."
        case .providerFailure(let failure): return failure.errorDescription
        }
    }
}
