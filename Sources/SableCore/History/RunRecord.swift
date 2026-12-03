import Foundation

public enum RunStatus: String, Codable, Equatable {
    case capturing
    case running
    case review
    case copied
    case pasted
    case discarded
    case failed
    case cancelled

    public var displayName: String {
        switch self {
        case .capturing:
            return "Capturing"
        case .running:
            return "Running"
        case .review:
            return "Review"
        case .copied:
            return "Copied"
        case .pasted:
            return "Pasted"
        case .discarded:
            return "Discarded"
        case .failed:
            return "Failed"
        case .cancelled:
            return "Cancelled"
        }
    }
}

/// The identifiers that keep a failed run attributable after its overlay has
/// closed: which check failed, what the provider answered, and which model the
/// request carried.
///
/// `errorMessage` is a sentence written for the user, and several causes can
/// share one. Telling a provider rejection from a local check afterwards needs
/// the status, code and request ID, which were otherwise shown once and lost.
/// Identifiers only: a provider's free-form message, the rewritten text and
/// credentials never enter history through this type.
public struct RunFailureDiagnostic: Codable, Equatable, Sendable {
    /// A stable name for the failure, such as "providerFailure" or "noModels".
    public var kind: String
    public var status: Int?
    public var code: String?
    public var parameter: String?
    public var requestID: String?
    /// The slug the request carried. For an automatic selection `RunRecord.model`
    /// is nil, so this is the only record of what was actually sent.
    public var model: String?
    public var modelListed: Bool?

    public init(kind: String, status: Int? = nil, code: String? = nil, parameter: String? = nil,
                requestID: String? = nil, model: String? = nil, modelListed: Bool? = nil) {
        self.kind = kind
        self.status = status
        self.code = code
        self.parameter = parameter
        self.requestID = requestID
        self.model = model
        self.modelListed = modelListed
    }

    /// Nil for errors that carry no generation or connection identity, such as
    /// a clipboard or capture failure, whose sentence already says everything.
    public init?(_ error: Error) {
        switch error {
        case let error as GenerationError:
            self.init(kind: error.diagnosticKind)
            if case .providerFailure(let failure) = error {
                status = failure.status
                code = failure.code
                parameter = failure.parameter
                requestID = failure.requestID
                model = failure.model
                modelListed = failure.modelListed
            }
        case let error as ConnectionError:
            // The kind is the case's name and is persisted, so renaming a
            // `ConnectionError` case changes what older history says. The
            // cases carry no associated values, so no message text can ride
            // along.
            self.init(kind: "connection.\(error)")
        default:
            return nil
        }
    }
}

/// History retains completed review buffers, including discarded edits. Optional
/// provider metadata keeps records from earlier app versions decodable.
public struct RunRecord: Codable, Equatable, Identifiable {
    public let id: UUID
    public var createdAt: Date
    public var completedAt: Date?
    public var status: RunStatus
    public var instruction: String
    public var selectedText: String
    public var screenshotPath: String?
    public var outputText: String?
    public var errorMessage: String?
    public var modeName: String?
    public var provider: GenerationProvider?
    /// The model the run's selection stored, from the mode's override or the
    /// app-wide default. Nil when the provider was asked to pick.
    public var model: String?
    /// Set on a failed generation. Absent in records from earlier versions.
    public var failure: RunFailureDiagnostic?

    public init(
        id: UUID,
        createdAt: Date,
        completedAt: Date?,
        status: RunStatus,
        instruction: String,
        selectedText: String,
        screenshotPath: String?,
        outputText: String?,
        errorMessage: String?,
        modeName: String? = nil,
        provider: GenerationProvider? = nil,
        model: String? = nil,
        failure: RunFailureDiagnostic? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.completedAt = completedAt
        self.status = status
        self.instruction = instruction
        self.selectedText = selectedText
        self.screenshotPath = screenshotPath
        self.outputText = outputText
        self.errorMessage = errorMessage
        self.modeName = modeName
        self.provider = provider
        self.model = model
        self.failure = failure
    }
}
