import Foundation

enum AudioFXConfigurationChangeScope: Sendable {
    /// A parameter-only edit that the owner may push into the running graph.
    case liveDSP
    /// A route/format edit that remains staged until Apply is pressed.
    case stagedRoute
    /// A structural edit that may require graph reconciliation.
    case structure
    /// An editor-appearance edit; ignored by the runtime.
    case ui
}

enum AudioFXConfigurationApplyImpact: String, Sendable, Equatable {
    case realtimeParameter
    case graphRebuild
    case routeRebuild
}

enum AudioFXEditorPersistenceError: Error, LocalizedError, Sendable {
    case missingSaveDestination
    case validationFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingSaveDestination:
            return "Choose a destination for this new configuration before saving."
        case .validationFailed(let message):
            return message
        }
    }
}

struct AudioFXAUParameterTarget: Sendable, Equatable {
    let effectInstanceID: String?
    let effectType: String?
    let parameterKey: String
    let auAddress: UInt64?
}

struct AudioFXConfigurationApplyRequest: Sendable, Equatable {
    let config: Config
    let impact: AudioFXConfigurationApplyImpact
    let target: AudioFXAUParameterTarget?
    let revision: UInt64
}

struct AudioFXEditorSnapshot: Sendable, Equatable {
    let config: Config
    let sourceURL: URL?
    let isDirty: Bool
    let routeNeedsApply: Bool
    let stagedOutputDeviceUID: String?
    let appliedOutputDeviceUID: String?
    let statusMessage: String
    let statusIsError: Bool
    let validationIssues: [ConfigurationValidationIssue]
    let revision: UInt64
}

struct AudioFXEditorCallbacks: Sendable {
    var onConfigurationChanged: (@Sendable (Config, AudioFXConfigurationChangeScope) -> Void)?
    var onApplyConfiguration: (@MainActor @Sendable (AudioFXConfigurationApplyRequest) async throws -> Void)?
    var onApplyRoute: (@MainActor @Sendable (Config, String?) async throws -> Void)?
    var onDocumentOpened: (@MainActor @Sendable (URL, Config) async throws -> Void)?
    var onDocumentSaved: (@Sendable (URL, Config) -> Void)?
    var onSnapshotChanged: (@MainActor @Sendable (AudioFXEditorSnapshot) -> Void)?

    init(
        onConfigurationChanged: (@Sendable (Config, AudioFXConfigurationChangeScope) -> Void)? = nil,
        onApplyConfiguration: (@MainActor @Sendable (AudioFXConfigurationApplyRequest) async throws -> Void)? = nil,
        onApplyRoute: (@MainActor @Sendable (Config, String?) async throws -> Void)? = nil,
        onDocumentOpened: (@MainActor @Sendable (URL, Config) async throws -> Void)? = nil,
        onDocumentSaved: (@Sendable (URL, Config) -> Void)? = nil,
        onSnapshotChanged: (@MainActor @Sendable (AudioFXEditorSnapshot) -> Void)? = nil
    ) {
        self.onConfigurationChanged = onConfigurationChanged
        self.onApplyConfiguration = onApplyConfiguration
        self.onApplyRoute = onApplyRoute
        self.onDocumentOpened = onDocumentOpened
        self.onDocumentSaved = onDocumentSaved
        self.onSnapshotChanged = onSnapshotChanged
    }
}
