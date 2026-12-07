import AppKit
import AgentVoice
import Combine
import Foundation
import OSLog

@MainActor
protocol MainWindowRouting: AnyObject {
    func showMainWindow()
    func closeMainWindow()
}

@MainActor
protocol SettingsWindowRouting: AnyObject {
    func showSettingsWindow()
}

@MainActor
protocol RecordingOverlayRouting: AnyObject {
    func updateOverlay(
        _ presentation: RecordingOverlayPresentation?,
        cancelAction: @escaping () -> Void
    )
}

@MainActor
final class DictaFlowAppState: ObservableObject {
    @Published private(set) var agentVoice: AgentVoiceCoordinator?
    private var agentVoiceModelObservation: AnyCancellable?
    private var agentVoiceOverlay: AgentVoiceOverlayCoordinator?
    private var recordingAudioLease: UUID?
    private var recordingInferenceLease: UUID?
    @Published private(set) var isMainWindowVisible = false
    @Published private(set) var isSettingsWindowVisible = false
    @Published private(set) var appAppearance: AppAppearance
    @Published private(set) var usesGlassWindowBackground: Bool
    @Published var agentVoiceTab: AgentVoiceTab = .general
    @Published var agentVoiceSpeechModelRequest: UUID?
    @Published var showsSpeechModelsDuringOnboarding = false
    @Published var dictationSettingsTab: DictationSettingsTab = .transcription
    @Published private(set) var textTone: TextTone
    private var recordingTone: TextTone = .original
    private(set) var recordingRefinementMode: RefinementMode = .smartCleanup
    @Published var mainWindowPage: MainWindowPage = .dictation {
        didSet { if mainWindowPage != .settings { cancelGlobalShortcutEditing() } }
    }
    @Published var settingsCategory: SettingsCategory = .general {
        didSet { if settingsCategory != .general { cancelGlobalShortcutEditing() } }
    }
    @Published private(set) var legacyDataLocations: [URL] = []
    @Published private(set) var hasCompletedMigration = false
    private let applicationSupportPaths: ApplicationSupportPaths?
    @Published var modelPickerPresentation: ModelPickerPresentation?
    @Published private(set) var interfaceIssue: InterfaceIssue?
    @Published private(set) var downloadCompletionNotice: DownloadCompletionNotice?
    @Published private(set) var microphonePermissionState: MicrophonePermissionState
    @Published private(set) var accessibilityPermissionState: AccessibilityPermissionState
    @Published private(set) var onboardingPresentation: OnboardingPresentation?
    @Published private(set) var isRequestingMicrophonePermission = false
    @Published private(set) var onboardingPracticeResult: OnboardingPracticeResult?
    @Published private(set) var recordingState: DictationRecordingState {
        didSet {
            updateRecordingOverlay()
        }
    }
    @Published private(set) var transcriptionState: TranscriptionPipelineState {
        didSet {
            updateRecordingOverlay()
        }
    }
    @Published private(set) var textInsertionState: TextInsertionState {
        didSet {
            updateRecordingOverlay()
        }
    }
    @Published private(set) var lastCapture: DictationCapture?
    @Published private(set) var retainedCaptures: [DictationCapture] = []
    @Published private(set) var retainedCaptureRetryText: String?
    @Published private(set) var lastTranscription: WhisperTranscriptionResult?
    @Published private(set) var lastTextInsertion: TextInsertionResult?
    @Published private(set) var statusMessage: String
    @Published private(set) var recordingFailureMessage: String?
    private var recordingAudioLevel: Double {
        didSet {
            updateRecordingOverlay()
        }
    }
    @Published private(set) var isHotkeyRegistered = false
    @Published private(set) var globalShortcut: GlobalShortcutDescriptor
    @Published private(set) var recordingPlaybackBehavior: RecordingPlaybackBehavior
    @Published private(set) var soundCuesEnabled: Bool
    @Published private(set) var soundCueStyle: SoundCueStyle
    @Published private(set) var soundCuePlaybackMessage: String?
    @Published private(set) var isEditingGlobalShortcut = false
    @Published private(set) var globalShortcutEditingMessage: String?
    @Published private(set) var isDeletingModel = false
    @Published private(set) var whisperDownloads: [WhisperModelDescriptor: ModelDownloadProgress] = [:]
    @Published private(set) var refinementDownloads: [RefinementModelDescriptor: ModelDownloadProgress] = [:]
    @Published private(set) var whisperDownloadErrors: [WhisperModelDescriptor: String] = [:]
    @Published private(set) var refinementDownloadErrors: [RefinementModelDescriptor: String] = [:]
    @Published private(set) var whisperEncoderDownloads: [WhisperModelDescriptor: ModelDownloadProgress] = [:]
    @Published private(set) var whisperEncoderDownloadErrors: [WhisperModelDescriptor: String] = [:]
    @Published private(set) var isRefinementRuntimeAvailable = false
    @Published private(set) var isRefinementServerPreparing = false
    @Published private(set) var refinementPromptText: String
    @Published private(set) var isRefinementPromptDirty = false
    @Published private(set) var hasCustomRefinementPrompt = false
    @Published private(set) var availableUpdate: AppRelease?
    @Published private(set) var isCheckingForUpdates = false
    @Published private(set) var updateCheckMessage: String?
    @Published private(set) var automaticallyChecksForUpdates: Bool

    let history: HistoryViewModel
    let historyStore: HistoryStoreProtocol?
    @Published private(set) var historyRetention: HistoryRetention
    @Published private(set) var voiceHistoryRetention: VoiceHistoryRetention
    @Published private(set) var isHistoryProcessing = false
    @Published private(set) var processingHistoryID: UUID?
    private var activeHistoryCapture: HistoryCapture?
    private var historyRetryTask: Task<Void, Never>?
    private var voiceHistoryRetentionTask: Task<Int?, Never>?

    let launchExperience: AppLaunchExperience
    @Published private(set) var whisperConfiguration: WhisperConfiguration
    @Published private(set) var refinementConfiguration: RefinementConfiguration
    @Published private(set) var vocabularySettings: VocabularySettings
    private var recordingVocabulary: VocabularySettings = .empty

    private let settingsStore: SettingsStoreProtocol
    private let permissionService: PermissionServiceProtocol
    private let audioRecorderService: AudioRecorderServiceProtocol
    private let audioOutputVolumeService: AudioOutputVolumeServiceProtocol
    private let soundCueService: SoundCueServiceProtocol
    private let hotkeyService: HotkeyServiceProtocol
    private let modelDownloadService: ModelDownloadServiceProtocol
    private let whisperService: WhisperServiceProtocol
    private let transcriptRefinementService: TranscriptRefinementServiceProtocol
    private let textRuntime: LlamaTextRuntime?
    private let inferenceCoordinator = LocalInferenceCoordinator()
    private var inferenceMemoryPressure: (any DispatchSourceMemoryPressure)?
    private var inferencePressureRevision = 0
    private(set) var localChat: LocalChatService?
    private var localChatShutdown: Task<Void, Never>?
    private var needsSequentialInference: Bool {
        ProcessInfo.processInfo.physicalMemory <= 8 * 1_073_741_824
    }
    private let refinementPromptStore: RefinementPromptStoreProtocol
    private let textInsertionService: TextInsertionServiceProtocol
    private let localNotificationService: LocalNotificationServiceProtocol
    private let appUpdateService: AppUpdateChecking
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "DictaFlow",
        category: "AppState"
    )
    private static let automaticUpdateCheckInterval: TimeInterval = 24 * 60 * 60
    private weak var mainWindowRouter: MainWindowRouting?
    private weak var settingsWindowRouter: SettingsWindowRouting?
    private weak var recordingOverlayRouter: RecordingOverlayRouting?
    private var workspaceObservers = Set<AnyCancellable>()
    private var recordingMeterTimer: Timer?
    private var soundCuePlaybackGeneration = 0
    private var recordingStartFeedbackTask: Task<Void, Never>?
    private var dictationToggleTask: Task<Void, Never>?
    private var whisperIdleEvictionTimer: Timer?
    private var refinementPreparationTask: Task<URL, Error>?
    private var refinementShutdownTask: Task<Void, Never>?
    private var refinementPreparationID = UUID()
    private var isTerminating = false
    private var isWarmingUpWhisperEncoder = false
    var whisperIdleEvictionInterval: TimeInterval = 600
    /// How long a download completion notice stays once the app is active.
    var downloadCompletionDismissInterval: TimeInterval = 5
    private var downloadCompletionDismissTask: Task<Void, Never>?
    private var pendingDownloadCompletionNotices: [DownloadCompletionNotice] = []
    private var isRecordingOverlaySessionActive = false
    @Published private(set) var lastKnownExternalTargetApplication: InsertionTargetApplication?
    private var pendingInsertionTargetApplication: InsertionTargetApplication?
    private var isOnboardingPracticeSession = false
    private var preservedStatusMessage: String?
    @Published private(set) var presetInstructionDrafts: [String: String] = [:]
    @Published private(set) var refinementWritingError: String?
    private var savedPresetInstructions: [String: String] = [:]
    private var savedRefinementPromptText: String
    private var activeWhisperDownloadTokens: [WhisperModelDescriptor: UUID] = [:]
    private var whisperModelsPendingEncoderDownload: Set<WhisperModelDescriptor> = []
    private var activeRefinementDownloadTokens: [RefinementModelDescriptor: UUID] = [:]
    private var activeWhisperEncoderDownloadTokens: [WhisperModelDescriptor: UUID] = [:]

    convenience init(paths: ApplicationSupportPaths, stores: ApplicationSupportMigration.Stores) {
        let audioRecorder = SystemAudioRecorderService()
        let runtime = LlamaTextRuntime()
        self.init(
            settingsStore: UserDefaultsSettingsStore(),
            permissionService: SystemPermissionService(),
            audioRecorderService: audioRecorder,
            audioOutputVolumeService: SystemAudioOutputVolumeService(),
            soundCueService: SoundCueService(),
            hotkeyService: CarbonHotkeyService(),
            modelDownloadService: WhisperModelDownloadService(modelsDirectoryURL: paths.sharedModels),
            whisperService: WhisperCPPService(),
            transcriptRefinementService: LlamaCLITranscriptRefinementService(runtime: runtime),
            refinementPromptStore: FileRefinementPromptStore(directoryURL: paths.current.appendingPathComponent("Prompts")),
            textInsertionService: SystemTextInsertionService(),
            localNotificationService: UserLocalNotificationService(),
            appUpdateService: GitHubReleaseUpdateService(),
            historyStore: stores.history,
            applicationSupportPaths: paths,
            textRuntime: runtime
        )
        // Hosted tests use isolated coordinator fixtures. Do not bind the user's socket
        // or recover/cancel speech from a separately running installed Dev app.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        agentVoice = AgentVoiceCoordinator(supportDirectory: paths.current, preparedStore: stores.voice,
                                           legacyModels: LiquidModelMigration(legacy: paths.legacy))
        observeAgentVoiceDownloads()
        if let agentVoice {
            agentVoiceOverlay = AgentVoiceOverlayCoordinator(voice: agentVoice) { [weak self] in
                self?.toggleDictation()
            }
        }
        localChat = LocalChatService(
            store: LocalChatStore(directory: paths.current.appendingPathComponent("Chat", isDirectory: true)),
            runtime: runtime, coordinator: inferenceCoordinator, modelDownloads: modelDownloadService
        ) { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.agentVoice?.waitForForegroundResources()
            if self.needsSequentialInference { await self.whisperService.unloadModel() }
        }
        inferenceCoordinator.cancelChat = { [weak self] in self?.localChat?.stop() }
        inferenceCoordinator.wakeVoice = { [weak self] in self?.agentVoice?.resumeQueuedSpeech() }
        agentVoice?.reserveSpeechResources = { [weak inferenceCoordinator] in inferenceCoordinator?.reserveVoice() }
        agentVoice?.releaseSpeechResources = { [weak inferenceCoordinator] in inferenceCoordinator?.releaseVoice($0) }
        agentVoice?.prepareSpeechResources = { [weak self] in
            guard let self else { throw CancellationError() }
            await self.whisperService.unloadModel()
            try Task.checkCancellation()
            try await runtime.retireForSpeech(interruptChat: false)
        }
        observeInferenceMemoryPressure()
        applyInitialVoiceHistoryRetention()
    }

    init(
        settingsStore: SettingsStoreProtocol,
        permissionService: PermissionServiceProtocol,
        audioRecorderService: AudioRecorderServiceProtocol,
        audioOutputVolumeService: AudioOutputVolumeServiceProtocol,
        soundCueService: SoundCueServiceProtocol,
        hotkeyService: HotkeyServiceProtocol,
        modelDownloadService: ModelDownloadServiceProtocol,
        whisperService: WhisperServiceProtocol,
        transcriptRefinementService: TranscriptRefinementServiceProtocol,
        refinementPromptStore: RefinementPromptStoreProtocol,
        textInsertionService: TextInsertionServiceProtocol,
        localNotificationService: LocalNotificationServiceProtocol,
        appUpdateService: AppUpdateChecking,
        historyStore: HistoryStoreProtocol? = nil,
        agentVoice: AgentVoiceCoordinator? = nil,
        applicationSupportPaths: ApplicationSupportPaths? = nil,
        textRuntime: LlamaTextRuntime? = nil
    ) {
        var initialRefinementConfiguration = settingsStore.refinementConfiguration
        if initialRefinementConfiguration.writingStyleVersion == 0 {
            if refinementPromptStore.hasCustomPromptTemplate() { initialRefinementConfiguration.mode = .diy }
            initialRefinementConfiguration.writingStyleVersion = 1
            settingsStore.saveRefinementConfiguration(initialRefinementConfiguration)
        }
        if initialRefinementConfiguration.writingStyleVersion < 2 {
            let installedRules = WritingStyleApplicationCatalog.starterRules.filter {
                NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.key) != nil
            }
            initialRefinementConfiguration.migrateAppStyles(installedStarterRules: installedRules)
            settingsStore.saveRefinementConfiguration(initialRefinementConfiguration)
        }
        if !RefinementModelDescriptor.allCases.contains(initialRefinementConfiguration.model), initialRefinementConfiguration.isEnabled {
            initialRefinementConfiguration.isEnabled = false
            settingsStore.saveRefinementConfiguration(initialRefinementConfiguration)
        }
        let initialPromptText = refinementPromptStore.promptTemplate()

        self.applicationSupportPaths = applicationSupportPaths
        self.legacyDataLocations = applicationSupportPaths?.legacyArtifacts() ?? []
        self.hasCompletedMigration = applicationSupportPaths.map {
            ApplicationSupportMigration.hasCompletedMigration(paths: $0)
        } ?? false
        self.historyStore = historyStore
        self.agentVoice = agentVoice
        self.history = HistoryViewModel(store: historyStore)
        self.historyRetention = settingsStore.historyRetention
        self.voiceHistoryRetention = settingsStore.voiceHistoryRetention
        self.appAppearance = settingsStore.appAppearance
        self.usesGlassWindowBackground = settingsStore.usesGlassWindowBackground
        self.settingsStore = settingsStore
        self.permissionService = permissionService
        self.audioRecorderService = audioRecorderService
        self.audioOutputVolumeService = audioOutputVolumeService
        self.soundCueService = soundCueService
        self.hotkeyService = hotkeyService
        self.modelDownloadService = modelDownloadService
        self.whisperService = whisperService
        self.transcriptRefinementService = transcriptRefinementService
        self.textRuntime = textRuntime
        self.refinementPromptStore = refinementPromptStore
        self.textInsertionService = textInsertionService
        self.localNotificationService = localNotificationService
        self.appUpdateService = appUpdateService
        self.launchExperience = settingsStore.shouldShowMainWindowOnLaunch ? .firstLaunch : .returningUser
        let initialVocabulary = settingsStore.vocabularySettings
        if !settingsStore.hasVocabularySettings {
            settingsStore.saveVocabularySettings(initialVocabulary)
        }
        var initialWhisperConfiguration = settingsStore.whisperConfiguration
        initialWhisperConfiguration.customVocabulary = initialVocabulary.enabledTerms
        self.vocabularySettings = initialVocabulary
        self.whisperConfiguration = initialWhisperConfiguration
        self.textTone = settingsStore.textTone
        self.refinementConfiguration = initialRefinementConfiguration
        self.refinementPromptText = initialPromptText
        self.savedRefinementPromptText = initialPromptText
        self.hasCustomRefinementPrompt = refinementPromptStore.hasCustomPromptTemplate()
        self.isSettingsWindowVisible = false
        self.microphonePermissionState = permissionService.currentMicrophonePermissionStatus()
        self.accessibilityPermissionState = AccessibilityPermissionState(
            isGranted: permissionService.isAccessibilityPermissionGranted(),
            hasRequestedBefore: settingsStore.hasRequestedAccessibilityPermission
        )
        self.onboardingPresentation = nil
        self.onboardingPracticeResult = nil
        self.recordingState = .idle
        self.transcriptionState = .idle
        self.textInsertionState = .idle
        self.lastCapture = nil
        self.lastTranscription = nil
        self.lastTextInsertion = nil
        self.statusMessage = ""
        self.recordingAudioLevel = 0
        self.globalShortcut = settingsStore.globalShortcut
        self.recordingPlaybackBehavior = settingsStore.recordingPlaybackBehavior
        self.soundCuesEnabled = settingsStore.soundCuesEnabled
        self.soundCueStyle = settingsStore.soundCueStyle
        self.globalShortcutEditingMessage = nil
        self.isRefinementRuntimeAvailable = false
        self.isRefinementServerPreparing = false
        self.availableUpdate = nil
        self.isCheckingForUpdates = false
        self.updateCheckMessage = nil
        self.automaticallyChecksForUpdates = settingsStore.automaticallyChecksForUpdates
        self.preservedStatusMessage = nil
        self.lastKnownExternalTargetApplication = Self.makeInsertionTargetApplication(from: NSWorkspace.shared.frontmostApplication)
        refinementWritingError = refinementPromptStore.loadError
        do {
            savedPresetInstructions = try refinementPromptStore.presetInstructions()
            presetInstructionDrafts = savedPresetInstructions
        } catch {
            refinementWritingError = "Could not load additional instructions. " + error.localizedDescription
        }
        configureWorkspaceObservers()
        observeAgentVoiceDownloads()
        updateStatusMessage()
        applyInitialVoiceHistoryRetention()
    }

    private static let recordingDuringLiquidCheck = "Omdo is checking the existing speech model. Try recording again when the check finishes."

    private func observeAgentVoiceDownloads() {
        guard let agentVoice else { return }
        let preparingSpeechModel = agentVoice.$isCheckingSpeechModel.combineLatest(agentVoice.$isRestoringLegacyModel)
            .map { checking, restoring in checking || restoring }
        agentVoiceModelObservation = agentVoice.$isModelReady.combineLatest(agentVoice.$modelDownloadProgress, agentVoice.$activeError,
                                                                          preparingSpeechModel)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _, _, checking in
                guard let self else { return }
                if !checking {
                    if self.interfaceIssue?.message == Self.recordingDuringLiquidCheck { self.interfaceIssue = nil }
                    if self.preservedStatusMessage == Self.recordingDuringLiquidCheck {
                        self.clearPreservedStatusMessage()
                        self.updateStatusMessage()
                    }
                }
                self.objectWillChange.send()
            }
        agentVoice.onModelDownloadFinished = { [weak self] result in
            switch result {
            case .success:
                self?.recordDownloadCompletion(.liquid(), kind: .completed, message: "Liquid LFM3-Audio-2B is ready.")
            case .failure(let error):
                self?.recordDownloadCompletion(.liquid(hasFailed: true), kind: .failed,
                                               message: "Could not download Liquid LFM3-Audio-2B. \(error.localizedDescription)")
            }
        }
    }

    var appVersionText: String {
        let marketingVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let buildVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String

        switch (marketingVersion, buildVersion) {
        case (.some(let marketingVersion), .some(let buildVersion)):
            return "\(marketingVersion) (\(buildVersion))"
        case (.some(let marketingVersion), .none):
            return marketingVersion
        default:
            return "Unknown"
        }
    }

    func updateRecognitionProvider(_ provider: SpeechRecognitionProvider) {
        guard !whisperSettingsLocked else { return }
        whisperConfiguration.recognitionProvider = provider
        settingsStore.saveWhisperConfiguration(whisperConfiguration)
        updateStatusMessage()
    }

    /// Selects the Liquid speech model. The recognition engine follows the
    /// selected provider, so callers never set the engine directly.
    func updateSpeechToLiquid() {
        guard !whisperSettingsLocked else { return }
        guard whisperConfiguration.recognitionProvider != .liquid else { return }
        whisperConfiguration.recognitionProvider = .liquid
        persistWhisperConfiguration()
        updateStatusMessage()
        resetWhisperIdleTimer()
    }

    var appDisplayNameText: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Omdo"
    }

    var updateStatusText: String {
        if isCheckingForUpdates {
            return "Checking GitHub for updates."
        }

        if let updateCheckMessage {
            return updateCheckMessage
        }

        if let availableUpdate {
            return "Version \(availableUpdate.version.displayString) is available."
        }

        if automaticallyChecksForUpdates {
            return "Omdo checks GitHub for a new release at most once per day."
        }

        return "Automatic update checks are off."
    }

    var menuBarStatusText: String {
        switch transcriptionState {
        case .idle:
            break
        case .transcribing:
            return "Running Whisper locally"
        case .transcribingLiquid:
            return "Running Liquid audio locally"
        case .refining:
            return "Refining locally"
        }

        switch textInsertionState {
        case .idle:
            break
        case .requestingAccessibilityPermission:
            return "Waiting for Accessibility permission"
        case .inserting(let targetApplicationName):
            return "Inserting into \(targetApplicationName ?? "target app")"
        }

        if recordingState.isRecording {
            return "Recording in progress"
        }

        if let lastTextInsertion {
            return lastTextInsertion.method.title
        }

        return "Ready"
    }

    var launchBehaviorText: String {
        launchExperience.summary
    }

    var dictationActionTitle: String {
        recordingState.isRecording ? "Stop Recording" : "Start Recording"
    }

    var isDictationActionDisabled: Bool {
        if isEditingGlobalShortcut || transcriptionState.isBusy || textInsertionState.isBusy || isHistoryProcessing || history.isMutating {
            return true
        }
        switch recordingState {
        case .requestingPermission, .starting, .stopping:
            return true
        case .idle, .recording:
            return false
        }
    }

    var dictationActionSymbolName: String {
        if recordingState.isRecording {
            return "stop.circle.fill"
        }

        if transcriptionState.isTranscribing || transcriptionState.isRefining {
            return "waveform.badge.magnifyingglass"
        }

        if textInsertionState.isBusy {
            return "text.cursor"
        }

        return "mic.circle.fill"
    }

    var dictationSummaryText: String {
        switch recordingState {
        case .idle:
            break
        case .requestingPermission:
            return "Requesting microphone access."
        case .starting:
            return "Preparing to record locally."
        case .recording(let startedAt, _):
            return "Recording since \(startedAt.formatted(date: .omitted, time: .standard))."
        case .stopping:
            return "Finalizing the local recording file."
        }

        switch transcriptionState {
        case .idle:
            break
        case .transcribing(let model):
            return "Transcribing locally with the \(model.displayName) model."
        case .transcribingLiquid:
            return "Transcribing locally with Liquid LFM3-Audio."
        case .refining(let model):
            return "Refining the transcript locally with \(model.displayName)."
        }

        switch textInsertionState {
        case .idle:
            break
        case .requestingAccessibilityPermission(let targetApplicationName):
            return "Requesting Accessibility permission before inserting into \(targetApplicationName ?? "the target app")."
        case .inserting(let targetApplicationName):
            return "Inserting the finished transcript into \(targetApplicationName ?? "the focused app")."
        }

        return "Ready to record, transcribe locally with Whisper, and insert text into the focused app."
    }

    var hotkeyDisplayText: String {
        globalShortcut.displayValue
    }

    var modelsDirectoryPath: String {
        modelDownloadService.modelsDirectoryURL.path
    }

    var refinementPromptsDirectoryPath: String {
        refinementPromptStore.promptsDirectoryURL.path
    }

    var refinementPromptStorageText: String {
        let source = hasCustomRefinementPrompt ? "custom file" : "built-in default"
        let dirtySuffix = isRefinementPromptDirty ? " Unsaved changes." : ""
        return "System prompt from \(source) in Application Support.\(dirtySuffix)"
    }

    var modelStatusText: String {
        switch transcriptionState {
        case .idle:
            if whisperConfiguration.recognitionProvider == .liquid {
                if agentVoice?.isRestoringLegacyModel == true { return "Restoring Liquid…" }
                if agentVoice?.isCheckingSpeechModel == true { return AgentVoiceCoordinator.checkingSpeechModelText }
                return agentVoice?.isModelReady == true ? "Liquid LFM3-Audio is ready." : "Download Liquid audio in Agent Voice, under Models."
            }
            if isWhisperModelPrepared(whisperConfiguration.model) {
                return "\(whisperConfiguration.model.displayName) model stored in \(modelsDirectoryPath)"
            }
            return "\(whisperConfiguration.model.displayName) is not prepared. Download it in Dictation → Transcription."
        case .transcribing(let model):
            return "Using \(model.displayName) from \(modelsDirectoryPath)"
        case .transcribingLiquid:
            return "Using Liquid LFM3-Audio locally."
        case .refining(let model):
            return "Using \(model.displayName) from \(modelsDirectoryPath)"
        }
    }

    var whisperConfigurationSummaryText: String {
        let refinementText = refinementConfiguration.isEnabled ? "Refinement On" : "Refinement Off"
        return "\(whisperConfiguration.taskMode.title) • \(whisperConfiguration.inputLanguage.displayName) • \(whisperConfiguration.speechModelName) • \(refinementText)"
    }

    var refinementStatusText: String {
        if isRefinementServerPreparing {
            return "Preparing \(refinementConfiguration.model.displayName) for this recording…"
        }

        if let unsupportedReason = refinementModelSupport(for: refinementConfiguration.model).unsupportedReason {
            return "\(refinementConfiguration.model.displayName) is unavailable on this Mac. \(unsupportedReason)"
        }

        if !isRefinementRuntimeAvailable {
            return missingRefinementRuntimeStatusText
        }

        if !isSelectedRefinementModelPrepared {
            return "Download \(refinementConfiguration.model.displayName) for local refinement. Your selected tone still applies until it is ready."
        }
        if refinementConfiguration.isEnabled {
            return "Loads when recording starts and sleeps after five minutes without use."
        }

        return "Refinement is off. Your selected tone still applies before insertion."
    }

    var hasPreparedRefinementModel: Bool {
        RefinementModelDescriptor.allCases.contains {
            modelDownloadService.isRefinementModelPrepared($0) && refinementModelSupport(for: $0).isSupported
        }
    }

    var isSelectedRefinementModelPrepared: Bool {
        isSelectedRefinementModelSupported && modelDownloadService.isRefinementModelPrepared(refinementConfiguration.model)
    }

    var isSelectedRefinementModelSupported: Bool {
        refinementModelSupport(for: refinementConfiguration.model).isSupported
    }

    var refinementHardwareProfile: MacHardwareProfile {
        MacHardwareProfile.current(modelsDirectoryURL: modelDownloadService.modelsDirectoryURL)
    }

    var refinementRecommendation: RefinementModelRecommendation {
        RefinementModelRecommendation(
            hardwareProfile: refinementHardwareProfile,
            preparedModels: preparedRefinementModels
        )
    }

    func refinementModelSupport(for model: RefinementModelDescriptor) -> RefinementModelSupport {
        refinementRecommendation.support(for: model)
    }

    func isRefinementModelSupported(_ model: RefinementModelDescriptor) -> Bool {
        refinementModelSupport(for: model).isSupported
    }

    func refinementModelDetailText(for model: RefinementModelDescriptor) -> String {
        if let reason = refinementModelSupport(for: model).unsupportedReason { return reason }
        return model.detailText
    }

    var whisperSettingsLocked: Bool {
        if isHistoryProcessing || history.isMutating { return true }
        if isDeletingModel {
            return true
        }

        switch recordingState {
        case .idle:
            break
        case .requestingPermission, .starting, .recording, .stopping:
            return true
        }

        return transcriptionState.isBusy || textInsertionState.isBusy
    }

    var refinementSettingsLocked: Bool {
        isRefinementServerPreparing || whisperSettingsLocked
    }

    var supportedWhisperLanguages: [WhisperLanguageOption] {
        WhisperLanguageCatalog.supportedLanguages
    }

    var commonWhisperLanguages: [WhisperLanguageOption] {
        WhisperLanguageCatalog.commonLanguages
    }

    var additionalWhisperLanguages: [WhisperLanguageOption] {
        WhisperLanguageCatalog.additionalLanguages
    }

    @Published private(set) var installedLocalModelFiles: [LocalModelFile] = []

    func refreshInstalledLocalModelFiles() {
        Task(priority: .utility) { [weak self, modelDownloadService] in
            let files = await Task.detached { modelDownloadService.installedModelFiles() }.value
            self?.installedLocalModelFiles = files
        }
    }

    func isWhisperModelPrepared(_ model: WhisperModelDescriptor) -> Bool {
        modelDownloadService.isWhisperModelPrepared(model)
    }

    func isDownloadingWhisperModel(_ model: WhisperModelDescriptor) -> Bool {
        whisperDownloads[model] != nil
    }

    func whisperDownloadProgress(for model: WhisperModelDescriptor) -> Double? {
        whisperDownloads[model]?.progress
    }

    func whisperDownloadStatusText(for model: WhisperModelDescriptor) -> String {
        whisperDownloads[model]?.statusText ?? ""
    }

    func whisperDownloadError(for model: WhisperModelDescriptor) -> String? {
        whisperDownloadErrors[model]
    }

    var visibleWhisperDownloadModels: [WhisperModelDescriptor] {
        let models = Set(whisperDownloads.keys).union(whisperDownloadErrors.keys)
        return WhisperModelDescriptor.allCases.filter { models.contains($0) }
    }

    func isWhisperEncoderPrepared(_ model: WhisperModelDescriptor) -> Bool {
        modelDownloadService.isWhisperEncoderPrepared(model)
    }

    func isDownloadingWhisperEncoder(_ model: WhisperModelDescriptor) -> Bool {
        whisperEncoderDownloads[model] != nil
    }

    func whisperEncoderDownloadProgress(for model: WhisperModelDescriptor) -> Double? {
        whisperEncoderDownloads[model]?.progress
    }

    func whisperEncoderDownloadStatusText(for model: WhisperModelDescriptor) -> String {
        whisperEncoderDownloads[model]?.statusText ?? ""
    }

    func whisperEncoderDownloadError(for model: WhisperModelDescriptor) -> String? {
        whisperEncoderDownloadErrors[model]
    }

    var visibleWhisperEncoderDownloadModels: [WhisperModelDescriptor] {
        let models = Set(whisperEncoderDownloads.keys).union(whisperEncoderDownloadErrors.keys)
        return WhisperModelDescriptor.allCases.filter { models.contains($0) }
    }

    func whisperEncoderFile(for model: WhisperModelDescriptor) -> LocalModelFile? {
        installedLocalModelFiles.first {
            $0.category == .whisperEncoder && $0.modelIdentifier == model.encoderModelIdentifier
        }
    }

    func isWhisperEncoderDownloaded(_ model: WhisperModelDescriptor) -> Bool {
        modelDownloadService.isWhisperEncoderDownloaded(model)
    }

    func isWhisperEncoderEnabled(_ model: WhisperModelDescriptor) -> Bool {
        modelDownloadService.isWhisperEncoderPrepared(model)
    }

    func whisperEncoderStatusText(for model: WhisperModelDescriptor) -> String {
        guard isWhisperEncoderDownloaded(model) else {
            return "Neural Engine encoder available · \(model.encoderApproximateSizeDescription)"
        }

        let size: String
        if let entry = whisperEncoderFile(for: model) {
            size = formattedLocalModelSize(entry.byteCount)
        } else {
            size = model.encoderApproximateSizeDescription
        }

        return isWhisperEncoderEnabled(model)
            ? "Neural Engine encoder on · \(size)"
            : "Neural Engine encoder off · \(size)"
    }

    func isDownloadingRefinementModel(_ model: RefinementModelDescriptor) -> Bool {
        refinementDownloads[model] != nil
    }

    func refinementDownloadProgress(for model: RefinementModelDescriptor) -> Double? {
        refinementDownloads[model]?.progress
    }

    func refinementDownloadStatusText(for model: RefinementModelDescriptor) -> String {
        refinementDownloads[model]?.statusText ?? ""
    }

    func refinementDownloadError(for model: RefinementModelDescriptor) -> String? {
        refinementDownloadErrors[model]
    }

    var visibleRefinementDownloadModels: [RefinementModelDescriptor] {
        let models = Set(refinementDownloads.keys).union(refinementDownloadErrors.keys)
        return RefinementModelDescriptor.allCases.filter { models.contains($0) }
    }

    func canDeleteWhisperModel(_ model: WhisperModelDescriptor) -> Bool {
        guard isWhisperModelPrepared(model), model != whisperConfiguration.model else {
            return false
        }

        return preparedWhisperModels.count >= 2
    }

    func isRefinementModelPrepared(_ model: RefinementModelDescriptor) -> Bool {
        modelDownloadService.isRefinementModelPrepared(model)
    }

    func canDeleteRefinementModel(_ model: RefinementModelDescriptor) -> Bool {
        !refinementSettingsLocked && !isDownloadingRefinementModel(model)
            && localChat?.protectedModels.contains(model) != true
            && (model != refinementConfiguration.model || !RefinementModelDescriptor.allCases.contains(model))
            && installedLocalModelFiles.contains {
                $0.category == .refinement && $0.modelIdentifier == model.modelIdentifier
            }
    }

    var unusedLocalModelFiles: [LocalModelFile] {
        installedLocalModelFiles.filter { file in
            !isActiveLocalModelFile(file) &&
                !activeRefinementDownloadTokens.keys.contains { $0.modelIdentifier == file.modelIdentifier }
        }
    }

    var canReviewUnusedModelDeletion: Bool {
        !refinementSettingsLocked && !unusedLocalModelFiles.isEmpty
    }

    var modelStorageStatusText: String {
        let installedFiles = installedLocalModelFiles

        guard !installedFiles.isEmpty else {
            return "No local model files are stored yet."
        }

        let unusedFiles = unusedLocalModelFiles

        guard !unusedFiles.isEmpty else {
            return "Only active local models are stored."
        }

        return "\(unusedFiles.count) unused \(unusedFiles.count == 1 ? "model" : "models") can be deleted to free \(formattedLocalModelSize(totalByteCount(for: unusedFiles)))."
    }

    func isActiveLocalModelFile(_ file: LocalModelFile) -> Bool {
        activeLocalModelIdentifiers.contains(file.modelIdentifier)
    }

    func formattedLocalModelSize(_ byteCount: Int64) -> String {
        Self.formattedByteCount(byteCount)
    }

    private var preparedRefinementModels: Set<RefinementModelDescriptor> {
        Set(RefinementModelDescriptor.allCases.filter { modelDownloadService.isRefinementModelPrepared($0) })
    }

    private var preparedWhisperModels: [WhisperModelDescriptor] {
        WhisperModelDescriptor.allCases.filter { modelDownloadService.isWhisperModelPrepared($0) }
    }

    private var activeLocalModelIdentifiers: Set<String> {
        var identifiers: Set<String> = [
            whisperConfiguration.model.modelIdentifier,
            whisperConfiguration.model.encoderModelIdentifier
        ]
        if RefinementModelDescriptor.allCases.contains(refinementConfiguration.model) {
            identifiers.insert(refinementConfiguration.model.modelIdentifier)
        }
        if let chatModels = localChat?.protectedModels { identifiers.formUnion(chatModels.map(\.modelIdentifier)) }
        return identifiers
    }

    var textInsertionStatusText: String {
        if let lastTextInsertion {
            return lastTextInsertion.summaryText
        }

        switch textInsertionState {
        case .idle:
            return "Automatic insertion will try Accessibility first, then paste, simulated typing, and finally a manual copy panel."
        case .requestingAccessibilityPermission(let targetApplicationName):
            return "Waiting for Accessibility approval before targeting \(targetApplicationName ?? "the current app")."
        case .inserting(let targetApplicationName):
            return "Trying to insert into \(targetApplicationName ?? "the current app")."
        }
    }

    var canInsertLastTranscription: Bool {
        guard let lastTranscription else {
            return false
        }

        return !lastTranscription.insertionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && recordingState == .idle
            && !transcriptionState.isBusy
            && !textInsertionState.isBusy
    }

    var canCopyLastTranscription: Bool {
        guard let lastTranscription else {
            return false
        }

        return !lastTranscription.insertionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func attach(mainWindowRouter: MainWindowRouting) {
        self.mainWindowRouter = mainWindowRouter
    }

    func attach(settingsWindowRouter: SettingsWindowRouting) {
        self.settingsWindowRouter = settingsWindowRouter
    }

    func attach(recordingOverlayRouter: RecordingOverlayRouting) {
        self.recordingOverlayRouter = recordingOverlayRouter
        updateRecordingOverlay()
    }

    func handleApplicationLaunch(showMainWindowAfterUpgrade: Bool = false) {
        history.start()
        removeIncompleteModelDownloads()
        refreshInstalledLocalModelFiles()
        refreshMicrophonePermissionStatus()
        prepareSoundCuesIfEnabled()
        refreshAccessibilityPermissionStatus()
        registerGlobalHotkey { [weak self] in self?.showMainWindow() }
        refreshRefinementRuntimeAvailability()
        restoreCachedAvailableUpdate()
        checkForUpdatesIfNeeded()

        if launchExperience == .firstLaunch {
            onboardingPresentation = .initialSetup
            showMainWindow()
        } else if microphonePermissionState != .granted || accessibilityPermissionState != .granted {
            onboardingPresentation = .permissionRecovery
            showMainWindow()
        } else if showMainWindowAfterUpgrade {
            showMainWindow()
        }

        updateStatusMessage()
    }

    func showMainWindow() {
        cancelGlobalShortcutEditing()
        mainWindowRouter?.showMainWindow()
    }

    func showMainWindowPage(_ page: MainWindowPage) {
        if page != .dictation { modelPickerPresentation = nil }
        if page != .settings {
            cancelGlobalShortcutEditing()
        }

        mainWindowPage = page
        mainWindowRouter?.showMainWindow()
    }

    func openSettingsWindow() {
        showMainWindowPage(.settings)
    }

    func showSettingsCategory(_ category: SettingsCategory) {
        settingsCategory = category
        showMainWindowPage(.settings)
    }

    var visibleSettingsCategories: [SettingsCategory] {
        Self.settingsCategories(hasCompletedMigration: hasCompletedMigration,
                                legacyDataExists: !legacyDataLocations.isEmpty)
    }

    static func settingsCategories(hasCompletedMigration: Bool, legacyDataExists: Bool) -> [SettingsCategory] {
        SettingsCategory.allCases.filter { $0 != .legacy || (hasCompletedMigration && legacyDataExists) }
    }

    /// Re-reads legacy visibility from disk. Call after `prepare()` and after deletion.
    func refreshLegacyDataState() {
        guard let applicationSupportPaths else {
            legacyDataLocations = []
            hasCompletedMigration = false
            return
        }
        legacyDataLocations = applicationSupportPaths.legacyArtifacts()
        hasCompletedMigration = ApplicationSupportMigration.hasCompletedMigration(paths: applicationSupportPaths)
        if legacyDataLocations.isEmpty, settingsCategory == .legacy {
            settingsCategory = .general
        }
    }

    /// Deletes only the legacy artifacts (and the Previous attempt folder when
    /// present). The Omdo Migration journal (`storage.json`) is never removed.
    /// Returns an error message on failure, or nil when everything was removed.
    @discardableResult
    func removeLegacyData() -> String? {
        refreshLegacyDataState()
        guard let applicationSupportPaths else { return nil }
        let journalURL = applicationSupportPaths.storageWork.appendingPathComponent("storage.json")
        var failures: [String] = []
        for url in legacyDataLocations where url != journalURL {
            do {
                guard try applicationSupportPaths.canRemoveLegacyArtifact(url) else {
                    failures.append("\(url.lastPathComponent): The path contains a symbolic link or points to active Omdo data.")
                    continue
                }
                try FileManager.default.removeItem(at: url)
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        refreshLegacyDataState()
        guard failures.isEmpty else {
            return "Could not remove some previous data. \(failures.joined(separator: " "))"
        }
        return nil
    }

    func showDictationSettings(_ tab: DictationSettingsTab) {
        modelPickerPresentation = nil
        dictationSettingsTab = tab
        showMainWindowPage(.dictation)
    }

    func showSpeechModels(focusing model: WhisperModelDescriptor? = nil) {
        dictationSettingsTab = .transcription
        showMainWindowPage(.dictation)
        refreshInstalledLocalModelFiles()
        modelPickerPresentation = ModelPickerPresentation(kind: .speech, modelIdentifier: model?.modelIdentifier)
    }

    func showAgentVoiceSpeechModels() {
        agentVoiceTab = .general
        agentVoiceSpeechModelRequest = UUID()
        showsSpeechModelsDuringOnboarding = onboardingPresentation != nil
        showMainWindowPage(.agentVoice)
    }

    var whisperFallbackCandidates: [WhisperModelDescriptor] {
        guard whisperConfiguration.recognitionProvider == .liquid else { return [] }
        let selected = whisperConfiguration.model
        return ([selected] + WhisperModelDescriptor.allCases.filter { $0 != selected }).filter(isWhisperModelPrepared)
    }

    func verifiedWhisperFallback(from candidates: [WhisperModelDescriptor]) async -> WhisperModelDescriptor? {
        for model in candidates {
            guard !Task.isCancelled else { return nil }
            if await modelDownloadService.verifiedWhisperModelURL(for: model) != nil { return model }
        }
        return nil
    }

    func useWhisperFallback(_ model: WhisperModelDescriptor) async -> String? {
        guard !whisperSettingsLocked, whisperConfiguration.recognitionProvider == .liquid else { return nil }
        let verified = await modelDownloadService.verifiedWhisperModelURL(for: model) != nil
        guard !Task.isCancelled, !isTerminating, !whisperSettingsLocked,
              whisperConfiguration.recognitionProvider == .liquid else { return nil }
        guard verified else {
            return "Couldn’t verify \(model.displayName). Move the old model file out of the models folder, then download a fresh copy in Dictation."
        }
        updateWhisperModel(model)
        return nil
    }

    func showRefinementModels(focusing model: RefinementModelDescriptor? = nil) {
        dictationSettingsTab = .refinement
        showMainWindowPage(.dictation)
        refreshInstalledLocalModelFiles()
        modelPickerPresentation = ModelPickerPresentation(kind: .refinement, modelIdentifier: model?.modelIdentifier)
    }

    func dismissInterfaceIssue() {
        interfaceIssue = nil
    }

    func updateTextTone(_ tone: TextTone) {
        guard !whisperSettingsLocked, !refinementSettingsLocked else { return }
        textTone = tone
        settingsStore.saveTextTone(tone)
    }

    func updateAutomaticallyChecksForUpdates(_ isEnabled: Bool) {
        guard automaticallyChecksForUpdates != isEnabled else {
            return
        }

        automaticallyChecksForUpdates = isEnabled
        settingsStore.saveAutomaticallyChecksForUpdates(isEnabled)
        updateCheckMessage = nil

        if isEnabled {
            checkForUpdatesIfNeeded()
        }
    }

    func checkForUpdates() {
        performUpdateCheck(userInitiated: true)
    }

    func openAvailableUpdate() {
        guard let availableUpdate, availableUpdate.hasTrustedReleasePageURL else {
            return
        }

        NSWorkspace.shared.open(availableUpdate.releasePageURL)
    }

    func closeMainWindow() {
        cancelGlobalShortcutEditing()
        mainWindowRouter?.closeMainWindow()
    }

    func toggleMainWindow() {
        isMainWindowVisible ? closeMainWindow() : showMainWindow()
    }

    func updateTaskMode(_ taskMode: WhisperTaskMode) {
        guard whisperConfiguration.taskMode != taskMode else {
            return
        }

        whisperConfiguration.taskMode = taskMode
        persistWhisperConfiguration()
        updateStatusMessage()
    }

    func updateAppAppearance(_ appearance: AppAppearance) {
        guard appAppearance != appearance else {
            return
        }
        settingsStore.saveAppAppearance(appearance)
        appAppearance = appearance
    }

    func updateUsesGlassWindowBackground(_ usesGlass: Bool) {
        guard usesGlassWindowBackground != usesGlass else { return }
        settingsStore.saveUsesGlassWindowBackground(usesGlass)
        usesGlassWindowBackground = usesGlass
    }

    func updateRecordingPlaybackBehavior(_ behavior: RecordingPlaybackBehavior) {
        guard !whisperSettingsLocked else {
            return
        }

        guard recordingPlaybackBehavior != behavior else {
            return
        }

        recordingPlaybackBehavior = behavior
        settingsStore.saveRecordingPlaybackBehavior(behavior)
        updateStatusMessage()
    }

    func updateSoundCuesEnabled(_ isEnabled: Bool) {
        soundCuesEnabled = isEnabled
        settingsStore.saveSoundCuesEnabled(isEnabled)
        soundCuePlaybackMessage = nil
        if isEnabled, !whisperSettingsLocked { try? soundCueService.prepare(style: soundCueStyle) }
        if !isEnabled {
            stopSoundCues()
        }
    }

    func updateSoundCueStyle(_ style: SoundCueStyle) {
        guard !whisperSettingsLocked, soundCueStyle != style else { return }
        stopSoundCues()
        soundCueStyle = style
        settingsStore.saveSoundCueStyle(style)
        soundCuePlaybackMessage = nil
        if soundCuesEnabled { try? soundCueService.prepare(style: style) }
    }

    func previewSoundCue(_ cue: SoundCue) {
        guard soundCuesEnabled, !whisperSettingsLocked else { return }
        stopSoundCues()
        soundCuePlaybackMessage = nil
        playSoundCue(cue)
    }

    private func stopSoundCues() {
        soundCuePlaybackGeneration += 1
        soundCueService.stop()
    }

    private func playSoundCue(_ cue: SoundCue) {
        let generation = soundCuePlaybackGeneration
        Task { @MainActor [weak self] in
            guard let self, generation == soundCuePlaybackGeneration else { return }
            await playSoundCueAndWait(cue, generation: generation)
        }
    }

    private func playSoundCueAndWait(_ cue: SoundCue, generation: Int) async {
        guard soundCuesEnabled, generation == soundCuePlaybackGeneration else { return }
        do {
            try await soundCueService.play(cue, style: soundCueStyle)
        } catch {
            guard generation == soundCuePlaybackGeneration else { return }
            logger.error("Could not play a sound cue: \(error.localizedDescription, privacy: .public)")
            soundCuePlaybackMessage = (error as? SoundCueServiceError)?.localizedDescription
                ?? "Could not play sound cues. Check your Mac's sound output or turn off sound cues here."
        }
    }

    func updateInputLanguage(_ inputLanguage: WhisperInputLanguage) {
        guard whisperConfiguration.inputLanguage != inputLanguage else {
            return
        }

        whisperConfiguration.inputLanguage = inputLanguage
        persistWhisperConfiguration()
        updateStatusMessage()
    }

    // MARK: Vocabulary

    var enabledVocabularyTerms: [String] { vocabularySettings.enabledTerms }
    var enabledVocabularyRules: [VocabularyReplacementRule] { vocabularySettings.enabledRules }

    private func persistVocabularySettings() {
        settingsStore.saveVocabularySettings(vocabularySettings)
        whisperConfiguration.customVocabulary = vocabularySettings.enabledTerms
        persistWhisperConfiguration()
        updateStatusMessage()
    }

    /// Saves an add/edit, or merges spellings into an existing entry from History.
    /// Returns a validation error to show inline, or nil on success.
    @discardableResult
    func saveVocabularyEntry(id editingID: UUID?, text: String, spellings: [String], isFromHistory: Bool = false) -> VocabularyValidationError? {
        guard !whisperSettingsLocked else { return .settingsLocked }
        if let error = vocabularySettings.validationError(text: text, spellings: spellings, editingID: editingID, isFromHistory: isFromHistory) {
            return error
        }
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = spellings.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if isFromHistory, editingID == nil, let existing = vocabularySettings.entry(matchingTerm: term) {
            var updated = existing
            for spelling in cleaned where !updated.replacementSpellings.contains(where: { VocabularySettings.normalizedKey($0) == VocabularySettings.normalizedKey(spelling) }) {
                updated.replacementSpellings.append(spelling)
            }
            if let index = vocabularySettings.entries.firstIndex(where: { $0.id == existing.id }) {
                vocabularySettings.entries[index] = updated
            }
        } else if let editingID, let index = vocabularySettings.entries.firstIndex(where: { $0.id == editingID }) {
            vocabularySettings.entries[index].text = term
            vocabularySettings.entries[index].replacementSpellings = cleaned
        } else {
            vocabularySettings.entries.append(VocabularyEntry(text: term, replacementSpellings: cleaned))
        }
        persistVocabularySettings()
        return nil
    }

    func deleteVocabularyEntry(id: UUID) {
        guard !whisperSettingsLocked else { return }
        vocabularySettings.entries.removeAll { $0.id == id }
        persistVocabularySettings()
    }

    func setVocabularyEntryEnabled(id: UUID, isEnabled: Bool) {
        guard !whisperSettingsLocked,
              let index = vocabularySettings.entries.firstIndex(where: { $0.id == id }) else { return }
        vocabularySettings.entries[index].isEnabled = isEnabled
        persistVocabularySettings()
    }

    func applyVocabularyReplacements(to text: String, rules: [VocabularyReplacementRule]) -> VocabularyReplacementResult? {
        guard !rules.isEmpty, !text.isEmpty else { return nil }
        let output = TextReplacementProcessor.apply(text, rules: rules)
        guard output.text != text, !output.appliedSpellings.isEmpty else { return nil }
        return VocabularyReplacementResult(text: output.text, appliedSpellings: output.appliedSpellings)
    }

    func updateRefinementEnabled(_ isEnabled: Bool) {
        guard !whisperSettingsLocked, refinementConfiguration.isEnabled != isEnabled else { return }
        if isEnabled {
            guard isSelectedRefinementModelSupported, isRefinementRuntimeAvailable else {
                setPreservedStatusMessage("Local refinement is unavailable. Check Dictation > Refinement.")
                showDictationSettings(.refinement)
                return
            }
            guard isSelectedRefinementModelPrepared else {
                setPreservedStatusMessage("Download \(refinementConfiguration.model.displayName) before turning on text refinement.")
                showDictationSettings(.refinement)
                return
            }
        }
        refinementConfiguration.isEnabled = isEnabled
        persistRefinementConfiguration()
        if !isEnabled { stopRefinement() }
        updateStatusMessage()
    }

    func updateRefinementModel(_ model: RefinementModelDescriptor) {
        guard !refinementSettingsLocked, RefinementModelDescriptor.allCases.contains(model), refinementConfiguration.model != model else { return }
        stopRefinement()
        refinementConfiguration.model = model
        persistRefinementConfiguration()
        refreshRefinementRuntimeAvailability()
        updateStatusMessage()
    }

    private func stopRefinement() {
        refinementPreparationID = UUID()
        let preparation = refinementPreparationTask
        preparation?.cancel()
        refinementPreparationTask = nil
        isRefinementServerPreparing = false
        let previousShutdown = refinementShutdownTask
        refinementShutdownTask = Task { [transcriptRefinementService] in
            await previousShutdown?.value
            await transcriptRefinementService.stop()
            _ = try? await preparation?.value
        }
    }

    func updateRefinementMode(_ mode: RefinementMode) {
        guard !refinementSettingsLocked else { return }
        refinementConfiguration.mode = mode
        persistRefinementConfiguration()
    }

    var effectiveRefinementStyle: RefinementStyleResolver.Resolution {
        RefinementStyleResolver.effectiveMode(for: lastKnownExternalTargetApplication?.bundleIdentifier, in: refinementConfiguration)
    }

    func updatePerAppStylesEnabled(_ enabled: Bool) {
        guard !refinementSettingsLocked else { return }
        refinementConfiguration.perAppStylesEnabled = enabled
        persistRefinementConfiguration()
    }

    func assignWritingStyle(_ mode: RefinementMode, to bundleIDs: Set<String>) {
        guard !refinementSettingsLocked else { return }
        for bundleID in bundleIDs { refinementConfiguration.appStyleRules[bundleID] = mode }
        persistRefinementConfiguration()
    }

    func removeWritingStyleRule(for bundleID: String) {
        guard !refinementSettingsLocked else { return }
        refinementConfiguration.appStyleRules.removeValue(forKey: bundleID)
        persistRefinementConfiguration()
    }

    var currentPresetInstructions: String {
        presetInstructionDrafts[refinementConfiguration.mode.rawValue] ?? ""
    }

    var isPresetInstructionsDirty: Bool {
        currentPresetInstructions != (savedPresetInstructions[refinementConfiguration.mode.rawValue] ?? "")
    }

    func updatePresetInstructions(_ text: String) {
        guard !refinementSettingsLocked else { return }
        presetInstructionDrafts[refinementConfiguration.mode.rawValue] = text
    }

    func savePresetInstructions() {
        guard !refinementSettingsLocked, refinementConfiguration.mode != .diy else { return }
        do {
            // Never replace instructions that failed to load. Re-read on Save so
            // repairing the file allows a retry without restarting the app.
            var updated = try refinementPromptStore.presetInstructions()
            updated[refinementConfiguration.mode.rawValue] = currentPresetInstructions
            try refinementPromptStore.savePresetInstructions(updated)
            savedPresetInstructions = updated
            for (key, value) in updated where presetInstructionDrafts[key] == nil {
                presetInstructionDrafts[key] = value
            }
            refinementWritingError = nil
        } catch {
            refinementWritingError = "Could not save additional instructions. Check preset-instructions.json in the local Prompts folder and retry. " + error.localizedDescription
        }
    }

    private func savedRefinementPromptTemplate(for mode: RefinementMode) -> String {
        RefinementPromptTemplate.template(for: mode,
            additionalInstructions: savedPresetInstructions[mode.rawValue] ?? "",
            diyPrompt: savedRefinementPromptText)
    }

    func savedEffectiveRefinementPrompt(taskMode: WhisperTaskMode) -> String {
        RefinementPromptTemplate.renderedInstructions(from: savedRefinementPromptTemplate(for: refinementConfiguration.mode), whisperTaskMode: taskMode)
    }

    func updateRefinementPromptText(_ promptText: String) {
        guard !refinementSettingsLocked else { return }
        refinementPromptText = promptText
        isRefinementPromptDirty = promptText != savedRefinementPromptText
    }

    func saveRefinementPromptText() {
        guard !refinementSettingsLocked else { return }
        do {
            try refinementPromptStore.savePromptTemplate(refinementPromptText)
            savedRefinementPromptText = refinementPromptText
            isRefinementPromptDirty = false
            hasCustomRefinementPrompt = true
            refinementWritingError = nil
            setPreservedStatusMessage("Saved the refinement system prompt in Application Support.")
            updateStatusMessage()
        } catch {
            refinementWritingError = "Could not save the system prompt. " + error.localizedDescription
            showMainWindow()
            updateStatusMessage()
        }
    }

    func resetActiveRefinementPrompt() {
        guard !refinementSettingsLocked else { return }
        do {
            try refinementPromptStore.resetPromptTemplate()
            reloadRefinementPromptText()
            setPreservedStatusMessage("Reset the refinement system prompt to the built-in default.")
            updateStatusMessage()
        } catch {
            setPreservedStatusMessage("Could not reset the refinement system prompt. \(error.localizedDescription)", issueTitle: "Could not reset the prompt")
            showMainWindow()
            updateStatusMessage()
        }
    }

    func refreshMicrophonePermissionStatus() {
        microphonePermissionState = permissionService.currentMicrophonePermissionStatus()
        updateStatusMessage()
    }

    private func prepareSoundCuesIfEnabled() {
        if soundCuesEnabled { try? soundCueService.prepare(style: soundCueStyle) }
    }

    func refreshAccessibilityPermissionStatus() {
        accessibilityPermissionState = resolvedAccessibilityPermissionState()
        updateStatusMessage()
    }

    func requestMicrophonePermissionForOnboarding() {
        guard !isRequestingMicrophonePermission else {
            return
        }

        isRequestingMicrophonePermission = true

        Task { [weak self] in
            guard let self else {
                return
            }

            let permissionState = await self.permissionService.requestMicrophonePermissionIfNeeded()

            await MainActor.run {
                self.microphonePermissionState = permissionState
                self.isRequestingMicrophonePermission = false
                self.updateStatusMessage()
            }
        }
    }

    func requestAccessibilityPermissionForOnboarding() {
        settingsStore.markAccessibilityPermissionRequested()
        _ = permissionService.requestAccessibilityPermission()
        accessibilityPermissionState = resolvedAccessibilityPermissionState()
        updateStatusMessage()
    }

    func advanceOnboarding() {
        guard var presentation = onboardingPresentation else {
            return
        }

        switch presentation.step {
        case .welcome:
            presentation.step = .permissions
        case .permissions:
            guard microphonePermissionState == .granted, accessibilityPermissionState == .granted else {
                return
            }

            if presentation.mode == .permissionRecovery {
                finishOnboardingPresentation(markInitialSetupComplete: false)
                return
            }

            presentation.step = .offlineModel
        case .offlineModel:
            guard isWhisperModelPrepared(whisperConfiguration.model) else {
                return
            }
            presentation.step = .shortcut
        case .shortcut:
            cancelGlobalShortcutEditing()
            presentation.step = .ready
        case .ready:
            finishOnboardingPresentation(markInitialSetupComplete: true)
            return
        }

        onboardingPresentation = presentation
    }

    func returnToPreviousOnboardingStep() {
        guard var presentation = onboardingPresentation else {
            return
        }

        if presentation.mode == .permissionRecovery {
            finishOnboardingPresentation(markInitialSetupComplete: false)
            return
        }

        guard let previousStep = presentation.step.previous else {
            return
        }

        cancelGlobalShortcutEditing()
        presentation.step = previousStep
        onboardingPresentation = presentation
    }

    var onboardingPracticeIsBusy: Bool {
        guard isOnboardingPracticeSession else {
            return false
        }

        return recordingState != .idle || transcriptionState.isBusy
    }

    private func finishOnboardingPresentation(markInitialSetupComplete: Bool) {
        if markInitialSetupComplete {
            settingsStore.markInitialWindowPresentationComplete()
        }

        onboardingPresentation = nil
        onboardingPracticeResult = nil
        isOnboardingPracticeSession = false
        cancelGlobalShortcutEditing()
        closeMainWindow()
        updateStatusMessage()
    }

    func refreshRefinementRuntimeAvailability() {
        let model = refinementConfiguration.model
        Task { [weak self] in
            guard let self else { return }
            let available = await self.transcriptRefinementService.isRuntimeAvailable(for: model)
            guard self.refinementConfiguration.model == model else { return }
            self.isRefinementRuntimeAvailable = available
            // Checking availability never starts a server or loads model weights.
            self.updateStatusMessage()
        }
    }

    private func prewarmRefinementModel(forceEnabled: Bool = false, duringRecording: Bool = false) {
        guard !isTerminating, (refinementConfiguration.isEnabled || forceEnabled), isSelectedRefinementModelPrepared,
              refinementPreparationTask == nil else { return }
        let model = refinementConfiguration.model
        let id = UUID()
        refinementPreparationID = id
        isRefinementServerPreparing = true
        let shutdown = refinementShutdownTask
        let audioLease = agentVoice?.acquireForeground()
        refinementPreparationTask = Task { [weak self, transcriptRefinementService, modelDownloadService] in
            defer {
                if let audioLease { self?.agentVoice?.releaseForeground(audioLease) }
                if self?.refinementPreparationID == id {
                    self?.isRefinementServerPreparing = false
                    self?.refinementPreparationTask = nil
                    self?.updateStatusMessage()
                }
            }
            await shutdown?.value
            try await self?.agentVoice?.waitForForegroundResources()
            try Task.checkCancellation()
            guard let modelURL = await modelDownloadService.verifiedRefinementModelURL(for: model) else {
                throw TranscriptRefinementServiceError.failedToRun("The model could not be verified. Remove it and download it again from Refinement.")
            }
            try Task.checkCancellation()
            try await transcriptRefinementService.prepare(modelURL: modelURL, forDictation: duringRecording)
            try Task.checkCancellation()
            return modelURL
        }
    }

    func downloadWhisperModelWithEncoder(_ model: WhisperModelDescriptor) {
        if isWhisperModelPrepared(model) {
            downloadWhisperEncoder(model)
            return
        }

        guard !isDownloadingWhisperModel(model) else { return }
        // Use the existing verified downloads, with the encoder starting only after the model succeeds.
        whisperModelsPendingEncoderDownload.insert(model)
        downloadWhisperModel(model)
    }

    func downloadWhisperModel(_ model: WhisperModelDescriptor) {
        if isWhisperModelPrepared(model) {
            updateWhisperModel(model)
            return
        }

        guard whisperDownloads[model] == nil else {
            return
        }

        whisperDownloadErrors[model] = nil
        let token = UUID()
        activeWhisperDownloadTokens[model] = token
        whisperDownloads[model] = ModelDownloadProgress(progress: nil, statusText: "Starting download")

        Task { [weak self] in
            guard let self else {
                return
            }

            do {
                _ = try await self.modelDownloadService.ensureModelAvailable(model) { [weak self] event in
                    Task { @MainActor [weak self] in
                        self?.applyWhisperDownloadEvent(event, for: model, token: token)
                    }
                }

                await MainActor.run {
                    self.finishWhisperDownload(model, token: token)
                }
            } catch is CancellationError {
                await MainActor.run {
                    self.discardWhisperDownload(model, token: token)
                }
            } catch {
                await MainActor.run {
                    self.failWhisperDownload(model, token: token, error: error)
                }
            }
        }
    }

    func downloadWhisperEncoder(_ model: WhisperModelDescriptor) {
        guard isWhisperModelPrepared(model) else {
            setPreservedStatusMessage("Download \(model.displayName) before adding its Neural Engine encoder.")
            return
        }

        guard !isWhisperEncoderDownloaded(model) else {
            return
        }

        guard whisperEncoderDownloads[model] == nil else {
            return
        }

        whisperEncoderDownloadErrors[model] = nil
        let token = UUID()
        activeWhisperEncoderDownloadTokens[model] = token
        whisperEncoderDownloads[model] = ModelDownloadProgress(progress: nil, statusText: "Starting download")

        Task { [weak self] in
            guard let self else {
                return
            }

            do {
                _ = try await self.modelDownloadService.ensureWhisperEncoderAvailable(model) { [weak self] event in
                    Task { @MainActor [weak self] in
                        self?.applyWhisperEncoderDownloadEvent(event, for: model, token: token)
                    }
                }

                await MainActor.run {
                    self.finishWhisperEncoderDownload(model, token: token)
                }
            } catch is CancellationError {
                await MainActor.run {
                    self.discardWhisperEncoderDownload(model, token: token)
                }
            } catch {
                await MainActor.run {
                    self.failWhisperEncoderDownload(model, token: token, error: error)
                }
            }
        }
    }

    func cancelWhisperEncoderDownload(_ model: WhisperModelDescriptor) {
        guard whisperEncoderDownloads[model] != nil else {
            return
        }

        Task { [modelDownloadService] in
            modelDownloadService.cancelDownload(modelIdentifier: model.encoderModelIdentifier)
        }
    }

    func setWhisperEncoderEnabled(_ enabled: Bool, for model: WhisperModelDescriptor) {
        guard isWhisperEncoderDownloaded(model),
              !isDownloadingWhisperEncoder(model) else {
            return
        }

        Task { [weak self] in
            guard let self else {
                return
            }

            do {
                try await self.modelDownloadService.setWhisperEncoderEnabled(enabled, for: model)

                if self.whisperConfiguration.model == model {
                    await self.whisperService.unloadModel()
                }

                await MainActor.run { [weak self] in
                    guard let self else {
                        return
                    }

                    self.refreshInstalledLocalModelFiles()

                    if enabled {
                        self.setPreservedStatusMessage("Turned on the \(model.displayName) Neural Engine encoder. It applies from the next recording.")
                    } else {
                        self.setPreservedStatusMessage("Turned off the \(model.displayName) Neural Engine encoder. Transcription falls back to Metal.")
                    }

                    self.updateStatusMessage()
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.setPreservedStatusMessage("Could not change the \(model.displayName) encoder setting. \(error.localizedDescription)", issueTitle: "Could not change encoder settings")
                    self?.updateStatusMessage()
                }
            }
        }
    }

    func removeWhisperEncoder(_ model: WhisperModelDescriptor) {
        if isDownloadingWhisperEncoder(model) {
            cancelWhisperEncoderDownload(model)
            setPreservedStatusMessage("Cancelled the \(model.displayName) encoder download.")
            updateStatusMessage()
            return
        }

        guard isWhisperEncoderDownloaded(model) else {
            return
        }

        Task { [weak self] in
            guard let self else {
                return
            }

            do {
                let freedBytes = try await self.modelDownloadService.deleteWhisperEncoder(model)

                await MainActor.run { [weak self] in
                    guard let self else {
                        return
                    }

                    if self.whisperConfiguration.model == model {
                        Task { [whisperService] in
                            await whisperService.unloadModel()
                        }
                    }

                    let freedSize = self.formattedLocalModelSize(freedBytes)
                    self.setPreservedStatusMessage("Removed the \(model.displayName) Neural Engine encoder and freed \(freedSize).")
                    self.updateStatusMessage()
                    self.refreshInstalledLocalModelFiles()
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.setPreservedStatusMessage("Could not remove the \(model.displayName) encoder. \(error.localizedDescription)", issueTitle: "Could not remove the encoder")
                    self?.updateStatusMessage()
                }
            }
        }
    }

    func updateWhisperModel(_ model: WhisperModelDescriptor) {
        guard whisperConfiguration.model != model || whisperConfiguration.recognitionProvider != .whisper else {
            return
        }

        guard isWhisperModelPrepared(model) else {
            setPreservedStatusMessage("Download \(model.displayName) in Dictation → Transcription before selecting it.", issueTitle: "Speech model is missing")
            showSpeechModels(focusing: model)
            return
        }

        whisperConfiguration.model = model
        whisperConfiguration.recognitionProvider = .whisper
        persistWhisperConfiguration()
        updateStatusMessage()
        resetWhisperIdleTimer()
    }

    func downloadRefinementModel(_ model: RefinementModelDescriptor) {
        guard !isDeletingModel else { return }
        guard isRefinementModelSupported(model) else {
            setPreservedStatusMessage(unsupportedRefinementModelMessage(for: model))
            return
        }

        guard isRefinementRuntimeAvailable else {
            setPreservedStatusMessage(missingRefinementRuntimeActionMessage)
            showRefinementModels(focusing: model)
            return
        }

        if isRefinementModelPrepared(model) {
            updateRefinementModel(model)
            return
        }

        guard refinementDownloads[model] == nil else {
            return
        }

        refinementDownloadErrors[model] = nil
        let token = UUID()
        activeRefinementDownloadTokens[model] = token
        refinementDownloads[model] = ModelDownloadProgress(progress: nil, statusText: "Starting download")

        Task { [weak self] in
            guard let self else {
                return
            }

            do {
                _ = try await self.modelDownloadService.ensureRefinementModelAvailable(model) { [weak self] event in
                    Task { @MainActor [weak self] in
                        self?.applyRefinementDownloadEvent(event, for: model, token: token)
                    }
                }

                await MainActor.run {
                    self.finishRefinementDownload(model, token: token)
                }
            } catch is CancellationError {
                await MainActor.run {
                    self.discardRefinementDownload(model, token: token)
                }
            } catch {
                await MainActor.run {
                    self.failRefinementDownload(model, token: token, error: error)
                }
            }
        }
    }

    func beginGlobalShortcutEditing() {
        guard !isEditingGlobalShortcut, !whisperSettingsLocked else {
            return
        }

        clearPreservedStatusMessage()
        globalShortcutEditingMessage = nil
        isEditingGlobalShortcut = true
        hotkeyService.unregisterToggleHotkey()
        isHotkeyRegistered = false
        updateStatusMessage()
    }

    func handleGlobalShortcutCandidate(_ shortcut: GlobalShortcutDescriptor?) {
        guard isEditingGlobalShortcut else {
            return
        }

        guard let shortcut else {
            globalShortcutEditingMessage = "Use at least one modifier with another key."
            updateStatusMessage()
            return
        }

        do {
            try registerToggleHotkey(shortcut)
        } catch {
            isHotkeyRegistered = false
            globalShortcutEditingMessage = error.localizedDescription
            updateStatusMessage()
            return
        }

        globalShortcut = shortcut
        settingsStore.saveGlobalShortcut(shortcut)
        isHotkeyRegistered = true
        isEditingGlobalShortcut = false
        globalShortcutEditingMessage = nil
        setPreservedStatusMessage("Global shortcut changed to \(shortcut.displayValue).")
        updateStatusMessage()
    }

    func cancelGlobalShortcutEditing() {
        guard isEditingGlobalShortcut else {
            return
        }

        isEditingGlobalShortcut = false
        globalShortcutEditingMessage = nil
        registerGlobalHotkey { [weak self] in self?.settingsCategory = .general }
        updateStatusMessage()
    }

    func toggleDictation() {
        guard !isEditingGlobalShortcut, dictationToggleTask == nil else {
            return
        }

        if onboardingPresentation?.step == .shortcut,
           recordingState == .idle,
           !transcriptionState.isBusy,
           !textInsertionState.isBusy {
            onboardingPracticeResult = nil
            isOnboardingPracticeSession = true
        }

        dictationToggleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await performDictationToggle()
            dictationToggleTask = nil
        }
    }

    func cancelRecording() async {
        if recordingState == .starting {
            let startup = dictationToggleTask
            startup?.cancel()
            recordingState = .stopping
            setRecordingOverlaySessionActive(false)
            updateStatusMessage()
            await startup?.value
            return
        }
        guard recordingState.isRecording else {
            return
        }
        defer { releaseRecordingAudioLease() }

        recordingState = .stopping
        let startFeedbackTask = cancelRecordingStartFeedback()
        stopRecordingMetering()

        do {
            try await audioRecorderService.discardRecording()
            await discardHistoryCapture()
            await finishRecordingFeedback(startFeedbackTask)
            playSoundCue(.stopRecording)
            recordingState = .idle
            pendingInsertionTargetApplication = nil
            isOnboardingPracticeSession = false
            setRecordingOverlaySessionActive(false)
            setPreservedStatusMessage("Recording cancelled.")
            updateStatusMessage()
        } catch {
            await discardHistoryCapture()
            await finishRecordingFeedback(startFeedbackTask)
            recordingState = .idle
            pendingInsertionTargetApplication = nil
            isOnboardingPracticeSession = false
            setRecordingOverlaySessionActive(false)
            setPreservedStatusMessage("Could not cancel recording cleanly. \(error.localizedDescription)", issueTitle: "Could not cancel recording")
            showMainWindow()
            updateStatusMessage()
        }
    }

    private func discardHistoryCapture() async {
        guard let capture = activeHistoryCapture else { return }
        activeHistoryCapture = nil
        do { try await historyStore?.discardCapture(capture.id) }
        catch { history.report(error) }
    }

    var canProcessHistory: Bool {
        recordingState == .idle && !transcriptionState.isBusy && !textInsertionState.isBusy
            && !isHistoryProcessing && !history.isMutating && dictationToggleTask == nil
    }

    var historyProcessingStatusText: String {
        if transcriptionState.isRefining {
            return isRefinementServerPreparing ? "Preparing refinement model…" : "Refining text…"
        }
        return transcriptionState.isTranscribing ? "Transcribing audio…" : "Opening recording…"
    }

    /// Returns an affected recording count when deletion needs confirmation,
    /// leaving retention and stored history unchanged until the user confirms.
    @discardableResult
    func updateHistoryRetention(_ retention: HistoryRetention, confirmedDeletion: Bool = false) async -> Int? {
        guard canProcessHistory, let historyStore else { return nil }
        isHistoryProcessing = true
        defer { isHistoryProcessing = false }
        await history.stopPlayback()
        do {
            if !confirmedDeletion {
                let count = try await historyStore.countRecordingsExpiring(retention: retention, now: Date())
                if count > 0 { return count }
            }
            try await historyStore.setRetention(retention)
            historyRetention = retention
            settingsStore.saveHistoryRetention(retention)
            await history.cleanup()
        } catch { history.report(error) }
        return nil
    }

    /// Voice retention twin of updateHistoryRetention: returns an affected
    /// interaction count when shortening needs confirmation, leaving the
    /// setting and stored history unchanged until the user confirms.
    /// No recording-pipeline guard: voice pruning is independent of dictation
    /// and defers pruning interactions with active attempts until they settle.
    @discardableResult
    func updateVoiceHistoryRetention(_ retention: VoiceHistoryRetention, confirmedDeletion: Bool = false) async -> Int? {
        let task = enqueueVoiceHistoryRetentionUpdate { state in
            guard let voice = state.agentVoice else { return nil }
            do {
                if !confirmedDeletion {
                    let count = try await voice.countVoiceInteractionsExpiring(retention)
                    if count > 0 { return count }
                }
                try await voice.setVoiceHistoryRetention(retention)
                state.voiceHistoryRetention = retention
                state.settingsStore.saveVoiceHistoryRetention(retention)
                await voice.pruneVoiceHistory()
            } catch {
                voice.reportStorageError(error)
            }
            return nil
        }
        return await task.value
    }

    private func applyInitialVoiceHistoryRetention() {
        guard agentVoice != nil else { return }
        let retention = voiceHistoryRetention
        enqueueVoiceHistoryRetentionUpdate { state in
            do { try await state.agentVoice?.setVoiceHistoryRetention(retention) }
            catch { state.agentVoice?.reportStorageError(error) }
            return nil
        }
    }

    /// MainActor methods can interleave at awaits. Keep the database write,
    /// history refresh, and preference publication in one ordered operation.
    @discardableResult
    private func enqueueVoiceHistoryRetentionUpdate(
        _ operation: @escaping @MainActor (DictaFlowAppState) async -> Int?
    ) -> Task<Int?, Never> {
        let previous = voiceHistoryRetentionTask
        let task = Task<Int?, Never> { [weak self] in
            _ = await previous?.value
            guard let self else { return nil }
            return await operation(self)
        }
        voiceHistoryRetentionTask = task
        return task
    }

    func retryHistoryTranscription(model: WhisperModelDescriptor? = nil) {
        guard canProcessHistory, let id = history.selectedID, let historyStore else { return }
        let previousText = history.displayedText
        history.retryMessages[id] = nil
        history.errorMessage = nil
        let retryTone = textTone
        let retryVocabulary = vocabularySettings
        let previousLatestAttemptID = history.detail?.transcriptions.first?.id
        var configuration = whisperConfiguration
        if let model { configuration.model = model; configuration.recognitionProvider = .whisper }
        processingHistoryID = id
        isHistoryProcessing = true
        let inferenceLease = inferenceCoordinator.beginDictation()
        historyRetryTask = Task { [weak self] in
            guard let self else { return }
            defer { inferenceCoordinator.endDictation(inferenceLease) }
            await history.stopPlayback()
            var acquired = false
            do {
                let url = try await historyStore.acquireAudio(id)
                acquired = true
                let entry = try await historyStore.detail(id).entry
                await transcribe(capture: DictationCapture(fileURL: url, duration: entry.duration, capturedAt: entry.capturedAt), historyID: id, insertResult: false, configuration: configuration, tone: retryTone, vocabulary: retryVocabulary)
                await historyStore.releaseAudio(id)
                acquired = false
                let updated = try await historyStore.detail(id)
                if let latest = updated.transcriptions.first, latest.id != previousLatestAttemptID, let result = latest.result {
                    let refined = updated.refinements.first { $0.transcriptionID == latest.id && $0.result != nil }?.result?.insertionText
                    let newText = (refined ?? result.insertionText).trimmingCharacters(in: .whitespacesAndNewlines)
                    let unchanged = newText == (previousText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    history.retryMessages[id] = unchanged ? "Retry complete. Text unchanged." : "Retry complete. Text updated."
                } else {
                    history.retryMessages[id] = "Retry did not complete. Previous results are kept."
                }
                await history.refresh()
                if history.selectedID == id,
                   let latest = history.detail?.transcriptions.first,
                   latest.id != previousLatestAttemptID, latest.result != nil {
                    await history.select(id)
                }
            } catch {
                history.report(error)
                history.retryMessages[id] = "Retry failed. Previous results are kept."
                if acquired { await historyStore.releaseAudio(id) }
            }
            processingHistoryID = nil
            isHistoryProcessing = false
            historyRetryTask = nil
        }
    }

    func retryHistoryRefinement() {
        guard canProcessHistory, let id = history.selectedID,
              let attempt = history.transcription, var result = attempt.result, let historyStore else { return }
        history.retryMessages[id] = nil
        history.errorMessage = nil
        result.toneFormatting = TextToneFormatter.format(result.text, tone: textTone,
            isEnglish: result.taskMode == .translateToEnglish || result.detectedLanguageCode == "en",
            protectedTerms: attempt.configuration.customVocabulary)
        let retryRules = vocabularySettings.enabledRules
        let retryProtectedTerms = vocabularySettings.enabledTerms
        let previousLatestRefinementID = history.refinements.first?.id
        processingHistoryID = id
        isHistoryProcessing = true
        let inferenceLease = inferenceCoordinator.beginDictation()
        historyRetryTask = Task { [weak self] in
            guard let self else { return }
            defer { inferenceCoordinator.endDictation(inferenceLease) }
            await history.stopPlayback()
            var acquired = false
            do {
                try await historyStore.acquireRecording(id)
                acquired = true
                _ = await refinedTranscriptionIfNeeded(result, historyTranscriptionID: attempt.id, forceEnabled: true, protectedTerms: retryProtectedTerms, replacementRules: retryRules)
                transcriptionState = .idle
                await historyStore.releaseAudio(id)
                acquired = false
                await history.refresh()
                if history.selectedID == id, history.selectedTranscriptionID == attempt.id,
                   let latest = history.refinements.first,
                   latest.id != previousLatestRefinementID, latest.result != nil {
                    history.selectTranscription()
                    history.retryMessages[id] = "Refinement complete. New result saved."
                }
                resetWhisperIdleTimer()
            } catch {
                history.report(error)
                if acquired { await historyStore.releaseAudio(id) }
            }
            processingHistoryID = nil
            isHistoryProcessing = false
            historyRetryTask = nil
        }
    }

    func copyHistoryText(_ text: String) {
        textInsertionService.copyTextToPasteboard(text)
    }

    func copySetupSnippet(_ text: String) {
        textInsertionService.copyTextToPasteboard(text)
    }

    func copyVoiceHistoryText(_ text: String) {
        textInsertionService.copyTextToPasteboard(text)
    }

    func insertHistoryText() {
        guard canProcessHistory, let result = history.transcription?.result else { return }
        var selected = result
        selected.refinement = history.showsOriginal ? nil : history.refinement?.result
        if history.showsOriginal { selected.toneFormatting = nil; selected.vocabularyReplacement = nil }
        if history.showsRawRefinement { selected.refinement?.toneFormatting = nil; selected.refinement?.vocabularyReplacement = nil }
        isHistoryProcessing = true
        historyRetryTask = Task { [weak self] in
            guard let self else { return }
            await insert(transcription: selected, targetApplication: captureCurrentInsertionTargetApplication())
            isHistoryProcessing = false
            historyRetryTask = nil
        }
    }

    func insertLastTranscription() {
        guard canInsertLastTranscription, let lastTranscription else {
            return
        }

        pendingInsertionTargetApplication = captureCurrentInsertionTargetApplication()

        Task { @MainActor [weak self] in
            await self?.insert(transcription: lastTranscription, targetApplication: self?.pendingInsertionTargetApplication)
        }
    }

    func copyLastTranscription() {
        guard let lastTranscription else {
            return
        }

        textInsertionService.copyTextToPasteboard(lastTranscription.insertionText)
        setPreservedStatusMessage("Copied the last transcript to the clipboard for manual paste.")
    }

    /// Copies the retained-capture Whisper retry result to the pasteboard for manual use.
    func copyRetainedCaptureRetryResult() {
        guard let retainedCaptureRetryText else { return }
        textInsertionService.copyTextToPasteboard(retainedCaptureRetryText)
        setPreservedStatusMessage("Copied the Whisper retry result to the clipboard.")
    }

    func openAccessibilitySettings() {
        permissionService.openAccessibilitySettings()
    }

    func openMicrophoneSettings() {
        permissionService.openMicrophoneSettings()
    }

    func openModelsFolder() {
        let modelsDirectoryURL = modelDownloadService.modelsDirectoryURL
        do {
            try FileManager.default.createDirectory(at: modelsDirectoryURL, withIntermediateDirectories: true)
            guard NSWorkspace.shared.open(modelsDirectoryURL) else {
                setPreservedStatusMessage("Finder could not open the model storage folder. Try again.", issueTitle: "Could not open storage")
                return
            }
        } catch {
            setPreservedStatusMessage("Could not open model storage. \(error.localizedDescription)", issueTitle: "Could not open storage")
        }
    }

    func openRefinementPromptsFolder() {
        let promptsDirectoryURL = refinementPromptStore.promptsDirectoryURL
        try? FileManager.default.createDirectory(at: promptsDirectoryURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(promptsDirectoryURL)
    }

    func cancelWhisperModelDownload(_ model: WhisperModelDescriptor) {
        whisperModelsPendingEncoderDownload.remove(model)
        guard whisperDownloads[model] != nil else {
            return
        }

        Task { [modelDownloadService] in
            modelDownloadService.cancelDownload(modelIdentifier: model.modelIdentifier)
        }
    }

    func cancelRefinementModelDownload(_ model: RefinementModelDescriptor) {
        guard refinementDownloads[model] != nil else {
            return
        }

        Task { [modelDownloadService] in
            modelDownloadService.cancelDownload(modelIdentifier: model.modelIdentifier)
        }
    }

    private func removeIncompleteModelDownloads() {
        let freedByteCount = modelDownloadService.removeIncompleteDownloads()

        if freedByteCount > 0 {
            logger.info("Removed \(freedByteCount, privacy: .public) bytes of partial model downloads.")
        }

        let orphanedByteCount = modelDownloadService.removeOrphanedEncoders()

        if orphanedByteCount > 0 {
            logger.info("Removed \(orphanedByteCount, privacy: .public) bytes of orphaned Neural Engine encoders.")
        }
    }

    private func deleteModelFiles(_ files: [LocalModelFile]) async throws -> Int64 {
        let textFiles = files.filter { $0.category == .refinement }
        let urls = textFiles.map(\.fileURL)
        let identifiers = Set(textFiles.map(\.modelIdentifier))
        let models = Set(RefinementModelDescriptor.storedModels.filter { identifiers.contains($0.modelIdentifier) })
        try localChat?.reserveDeletion(models)
        defer { localChat?.releaseDeletion(models) }
        try await textRuntime?.reserveDeletion(of: urls)
        do {
            let count = try await modelDownloadService.deleteModelFiles(files)
            await textRuntime?.releaseDeletion(of: urls)
            return count
        } catch {
            await textRuntime?.releaseDeletion(of: urls)
            throw error
        }
    }

    func deleteUnusedModelFiles(matching candidates: [LocalModelFile]) {
        guard !refinementSettingsLocked else {
            setPreservedStatusMessage("Wait until the current recording, transcription, or refinement server startup finishes before deleting models.")
            return
        }

        let candidateIdentifiers = Set(candidates.map(\.modelIdentifier))
        let filesToDelete = unusedLocalModelFiles.filter { candidateIdentifiers.contains($0.modelIdentifier) }

        guard !filesToDelete.isEmpty else {
            setPreservedStatusMessage("No unused local models are available to delete.")
            return
        }

        isDeletingModel = true

        Task { [weak self, transcriptRefinementService] in
            guard let self else {
                return
            }

            do {
                await self.refinementShutdownTask?.value
                let unusedIdentifiers = Set(self.unusedLocalModelFiles.map(\.modelIdentifier))
                let eligibleFiles = filesToDelete.filter { unusedIdentifiers.contains($0.modelIdentifier) }
                guard !eligibleFiles.isEmpty else {
                    self.isDeletingModel = false
                    self.setPreservedStatusMessage("No unused local models are available to delete.")
                    self.updateStatusMessage()
                    return
                }
                let deletedByteCount = try await self.deleteModelFiles(eligibleFiles)

                if eligibleFiles.contains(where: { $0.category == .refinement }) {
                    await transcriptRefinementService.reloadModels()
                }

                await MainActor.run {
                    self.isDeletingModel = false
                    let fileCount = eligibleFiles.count
                    self.setPreservedStatusMessage("Deleted \(fileCount) unused \(fileCount == 1 ? "model" : "models") and freed \(self.formattedLocalModelSize(deletedByteCount)).", issueTitle: "Model cleanup complete", severity: .information)
                    self.updateStatusMessage()
                    self.refreshInstalledLocalModelFiles()
                }
            } catch {
                await MainActor.run {
                    self.isDeletingModel = false
                    self.setPreservedStatusMessage("Could not delete unused models. \(error.localizedDescription)", issueTitle: "Could not remove unused models")
                    self.updateStatusMessage()
                    self.refreshInstalledLocalModelFiles()
                }
            }
        }
    }

    func deleteRefinementModel(_ model: RefinementModelDescriptor) {
        guard !refinementSettingsLocked else {
            setPreservedStatusMessage("Wait until the current recording, transcription, or refinement server startup finishes before deleting a model.")
            return
        }

        guard model != refinementConfiguration.model || !RefinementModelDescriptor.allCases.contains(model) else {
            setPreservedStatusMessage("Select another refinement model before removing this one.")
            return
        }

        guard localChat?.selectedModel != model else {
            setPreservedStatusMessage("Choose another model in Local Chat before removing this one.")
            return
        }

        guard !isDownloadingRefinementModel(model) else {
            setPreservedStatusMessage("Cancel the model download before removing it.")
            return
        }

        guard let file = installedLocalModelFiles.first(where: {
            $0.category == .refinement && $0.modelIdentifier == model.modelIdentifier
        }) else {
            setPreservedStatusMessage("The \(model.displayName) model is not downloaded.")
            return
        }

        isDeletingModel = true
        clearPreservedStatusMessage()
        updateStatusMessage()

        Task { [weak self, transcriptRefinementService] in
            guard let self else {
                return
            }

            do {
                await self.refinementShutdownTask?.value
                let deletedByteCount = try await self.deleteModelFiles([file])
                await transcriptRefinementService.reloadModels()

                await MainActor.run {
                    self.isDeletingModel = false

                    let freedSpace = self.formattedLocalModelSize(deletedByteCount)
                    self.setPreservedStatusMessage("Deleted \(model.displayName) and freed \(freedSpace).")
                    self.updateStatusMessage()
                    self.refreshInstalledLocalModelFiles()
                }
            } catch {
                await MainActor.run {
                    self.isDeletingModel = false
                    self.setPreservedStatusMessage("Could not delete \(model.displayName). \(error.localizedDescription)", issueTitle: "Could not remove the model")
                    self.showRefinementModels(focusing: model)
                    self.updateStatusMessage()
                }
            }
        }
    }

    func deleteWhisperModel(_ model: WhisperModelDescriptor) {
        guard !whisperSettingsLocked else {
            setPreservedStatusMessage("Wait until the current recording, transcription, or model operation finishes before deleting a model.")
            return
        }

        guard let file = installedLocalModelFiles.first(where: {
            $0.category == .whisper && $0.modelIdentifier == model.modelIdentifier
        }) else {
            setPreservedStatusMessage("The \(model.displayName) model is not downloaded.")
            return
        }

        let otherPreparedModels = WhisperModelDescriptor.allCases.filter {
            $0 != model && modelDownloadService.isWhisperModelPrepared($0)
        }

        guard !otherPreparedModels.isEmpty else {
            setPreservedStatusMessage("Keep at least one downloaded Whisper model. Download another model before deleting \(model.displayName).")
            return
        }

        guard whisperConfiguration.model != model else {
            setPreservedStatusMessage("Select another model before deleting \(model.displayName).")
            return
        }

        isDeletingModel = true
        clearPreservedStatusMessage()
        updateStatusMessage()

        Task { [weak self] in
            guard let self else {
                return
            }

            do {
                self.modelDownloadService.cancelDownload(modelIdentifier: model.encoderModelIdentifier)
                let deletedByteCount = try await self.modelDownloadService.deleteModelFiles([file])
                let encoderByteCount: Int64
                do {
                    encoderByteCount = try await self.modelDownloadService.deleteWhisperEncoder(model)
                } catch {
                    await MainActor.run {
                        self.isDeletingModel = false
                        self.setPreservedStatusMessage(
                            "Deleted \(model.displayName), but could not delete its Neural Engine encoder. \(error.localizedDescription)",
                            issueTitle: "Could not remove the encoder"
                        )
                        self.updateStatusMessage()
                        self.refreshInstalledLocalModelFiles()
                    }
                    return
                }
                let totalFreedBytes = deletedByteCount + encoderByteCount

                await MainActor.run {
                    self.isDeletingModel = false

                    let freedSpace = self.formattedLocalModelSize(totalFreedBytes)
                    self.setPreservedStatusMessage("Deleted \(model.displayName) and freed \(freedSpace).")
                    self.updateStatusMessage()
                    self.refreshInstalledLocalModelFiles()
                }
            } catch {
                await MainActor.run {
                    self.isDeletingModel = false
                    self.setPreservedStatusMessage("Could not delete \(model.displayName). \(error.localizedDescription)", issueTitle: "Could not remove the model")
                    self.showSpeechModels(focusing: model)
                    self.updateStatusMessage()
                }
            }
        }
    }

    func prepareForTermination() {
        isTerminating = true
        inferenceMemoryPressure?.cancel()
        inferenceCoordinator.shutdown()
        localChatShutdown = Task { [localChat, textRuntime] in
            await localChat?.shutdown()
            await textRuntime?.shutdown()
        }
        agentVoice?.shutdown()
        historyRetryTask?.cancel()
        history.shutdown()
        dictationToggleTask?.cancel()
        for capture in retainedCaptures {
            removeTemporaryCapture(capture, shouldSurfaceFailure: false)
        }
        cancelRecordingStartFeedback()
        stopSoundCues()
        stopRecordingMetering()
        audioRecorderService.shutdown()
        cancelWhisperIdleTimer()
        restoreRecordingPlaybackAdjustmentForTermination()
        recordingOverlayRouter?.updateOverlay(nil, cancelAction: {})
        hotkeyService.unregisterToggleHotkey()
        stopRefinement()
    }

    func waitForRefinementShutdown() async {
        await localChatShutdown?.value
        await refinementShutdownTask?.value
        await agentVoice?.waitForShutdown()
    }

    func quit() {
        NSApp.terminate(nil)
    }

    func mainWindowDidOpen() {
        isMainWindowVisible = true
        scheduleDownloadCompletionDismissal()
        updateStatusMessage()
    }

    func mainWindowDidClose() {
        cancelGlobalShortcutEditing()
        pauseDownloadCompletionDismissal()
        isMainWindowVisible = false
        updateStatusMessage()
    }

    func settingsWindowDidOpen() {
        isSettingsWindowVisible = true
        updateStatusMessage()
    }

    func settingsWindowDidClose() {
        cancelGlobalShortcutEditing()
        isSettingsWindowVisible = false
        updateStatusMessage()
    }

    private func registerGlobalHotkey(onFailure: () -> Void) {
        do {
            try registerToggleHotkey(globalShortcut)
            isHotkeyRegistered = true
        } catch {
            isHotkeyRegistered = false
            setPreservedStatusMessage(error.localizedDescription, issueTitle: "Recording shortcut is unavailable")
            onFailure()
        }
    }

    private func registerToggleHotkey(_ shortcut: GlobalShortcutDescriptor) throws {
        try hotkeyService.registerToggleHotkey(shortcut) { [weak self] in
            self?.toggleDictation()
        }
    }

    func dismissDownloadCompletionNotice() {
        downloadCompletionDismissTask?.cancel()
        downloadCompletionDismissTask = nil
        downloadCompletionNotice = pendingDownloadCompletionNotices.isEmpty
            ? nil
            : pendingDownloadCompletionNotices.removeFirst()
        if downloadCompletionNotice != nil {
            scheduleDownloadCompletionDismissal()
        }
    }

    private func recordDownloadCompletion(_ activity: ModelDownloadActivity, kind: DownloadCompletionNotice.Kind, message: String) {
        let notice = DownloadCompletionNotice(activity: activity, kind: kind, message: message)
        if downloadCompletionNotice == nil {
            downloadCompletionNotice = notice
            scheduleDownloadCompletionDismissal()
        } else {
            pendingDownloadCompletionNotices.append(notice)
        }
    }

    /// Starts the dismissal countdown. The countdown only runs while the
    /// app is active, so a notice posted while the user is in another app
    /// stays visible until they return and the interval elapses.
    private func scheduleDownloadCompletionDismissal(assumingActive: Bool = false) {
        downloadCompletionDismissTask?.cancel()
        downloadCompletionDismissTask = nil
        guard let notice = downloadCompletionNotice,
              isMainWindowVisible,
              assumingActive || NSApplication.shared.isActive else {
            return
        }
        let interval = downloadCompletionDismissInterval
        downloadCompletionDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(interval))
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard self?.downloadCompletionNotice?.id == notice.id else { return }
                self?.dismissDownloadCompletionNotice()
            }
        }
    }

    private func pauseDownloadCompletionDismissal() {
        downloadCompletionDismissTask?.cancel()
        downloadCompletionDismissTask = nil
    }

    private func applyWhisperDownloadEvent(_ event: ModelDownloadEvent, for model: WhisperModelDescriptor, token: UUID) {
        guard activeWhisperDownloadTokens[model] == token, whisperDownloads[model] != nil else {
            return
        }

        switch event {
        case .located:
            break
        case .starting(let expectedBytes):
            whisperDownloads[model] = ModelDownloadProgress(
                progress: nil,
                statusText: formattedModelProgress(bytesWritten: 0, totalBytes: expectedBytes)
            )
        case .downloading(let bytesWritten, let totalBytes):
            let progress: Double?
            if let totalBytes, totalBytes > 0 {
                progress = min(1, max(0, Double(bytesWritten) / Double(totalBytes)))
            } else {
                progress = nil
            }
            whisperDownloads[model] = ModelDownloadProgress(
                progress: progress,
                statusText: formattedModelProgress(bytesWritten: bytesWritten, totalBytes: totalBytes)
            )
        case .finished:
            whisperDownloads[model]?.statusText = "Finishing download"
        }
    }

    private func finishWhisperDownload(_ model: WhisperModelDescriptor, token: UUID) {
        guard activeWhisperDownloadTokens[model] == token else {
            return
        }

        activeWhisperDownloadTokens[model] = nil
        whisperDownloads[model] = nil
        whisperDownloadErrors[model] = nil

        let otherPreparedModels = WhisperModelDescriptor.allCases.filter {
            $0 != model && isWhisperModelPrepared($0)
        }

        if whisperConfiguration.model == model {
            setPreservedStatusMessage("Downloaded \(model.displayName). It is ready for future recordings.")
        } else if otherPreparedModels.isEmpty {
            whisperConfiguration.model = model
            persistWhisperConfiguration()
            setPreservedStatusMessage("Downloaded \(model.displayName). It is now selected for future recordings.")
        } else {
            setPreservedStatusMessage("Downloaded \(model.displayName) in the background. Still using \(whisperConfiguration.model.displayName).")
        }

        updateStatusMessage()
        refreshInstalledLocalModelFiles()
        if whisperModelsPendingEncoderDownload.remove(model) != nil {
            downloadWhisperEncoder(model)
        } else {
            recordDownloadCompletion(
                ModelDownloadActivity(target: .speech(model), name: "Whisper \(model.displayName)", title: "\(model.displayName) · Downloaded", progress: nil, statusText: "", hasFailed: false),
                kind: .completed,
                message: "Whisper \(model.displayName) is ready."
            )
        }
    }

    private func discardWhisperDownload(_ model: WhisperModelDescriptor, token: UUID) {
        guard activeWhisperDownloadTokens[model] == token else {
            return
        }

        activeWhisperDownloadTokens[model] = nil
        whisperModelsPendingEncoderDownload.remove(model)
        whisperDownloads[model] = nil
        setPreservedStatusMessage("Cancelled the \(model.displayName) download. The partial file was removed. Downloading again starts from the beginning.")
        updateStatusMessage()
    }

    private func failWhisperDownload(_ model: WhisperModelDescriptor, token: UUID, error: Error) {
        guard activeWhisperDownloadTokens[model] == token else {
            return
        }

        activeWhisperDownloadTokens[model] = nil
        whisperModelsPendingEncoderDownload.remove(model)
        whisperDownloads[model] = nil
        let message = "Could not download \(model.displayName). \(error.localizedDescription)"
        whisperDownloadErrors[model] = message
        setPreservedStatusMessage(message)
        recordDownloadCompletion(
            ModelDownloadActivity(target: .speech(model), name: "Whisper \(model.displayName)", title: "\(model.displayName) download failed. Review download.", progress: nil, statusText: "", hasFailed: true),
            kind: .failed,
            message: message
        )
        updateStatusMessage()
    }

    private func applyWhisperEncoderDownloadEvent(_ event: ModelDownloadEvent, for model: WhisperModelDescriptor, token: UUID) {
        guard activeWhisperEncoderDownloadTokens[model] == token, whisperEncoderDownloads[model] != nil else {
            return
        }

        switch event {
        case .located:
            break
        case .starting(let expectedBytes):
            whisperEncoderDownloads[model] = ModelDownloadProgress(
                progress: nil,
                statusText: formattedModelProgress(bytesWritten: 0, totalBytes: expectedBytes)
            )
        case .downloading(let bytesWritten, let totalBytes):
            let progress: Double?
            if let totalBytes, totalBytes > 0 {
                progress = min(1, max(0, Double(bytesWritten) / Double(totalBytes)))
            } else {
                progress = nil
            }
            whisperEncoderDownloads[model] = ModelDownloadProgress(
                progress: progress,
                statusText: formattedModelProgress(bytesWritten: bytesWritten, totalBytes: totalBytes)
            )
        case .finished:
            whisperEncoderDownloads[model]?.statusText = "Unpacking encoder"
        }
    }

    private func finishWhisperEncoderDownload(_ model: WhisperModelDescriptor, token: UUID) {
        guard activeWhisperEncoderDownloadTokens[model] == token else {
            return
        }

        activeWhisperEncoderDownloadTokens[model] = nil
        whisperEncoderDownloads[model] = nil
        whisperEncoderDownloadErrors[model] = nil

        guard isWhisperModelPrepared(model) else {
            Task { [modelDownloadService] in
                try? await modelDownloadService.deleteWhisperEncoder(model)
            }
            setPreservedStatusMessage("The \(model.displayName) model was removed before its encoder finished downloading, so the encoder was discarded.")
            updateStatusMessage()
            return
        }

        setPreservedStatusMessage("Downloaded the \(model.displayName) Neural Engine encoder.")
        updateStatusMessage()
        refreshInstalledLocalModelFiles()
        recordDownloadCompletion(
            ModelDownloadActivity(target: .encoder(model), name: "Whisper \(model.displayName) encoder", title: "\(model.displayName) encoder · Downloaded", progress: nil, statusText: "", hasFailed: false),
            kind: .completed,
            message: "Whisper \(model.displayName) encoder is ready."
        )

        Task { [weak self] in
            await self?.activateWhisperEncoder(model)
        }
    }

    private func discardWhisperEncoderDownload(_ model: WhisperModelDescriptor, token: UUID) {
        guard activeWhisperEncoderDownloadTokens[model] == token else {
            return
        }

        activeWhisperEncoderDownloadTokens[model] = nil
        whisperEncoderDownloads[model] = nil
        refreshInstalledLocalModelFiles()

        guard isWhisperModelPrepared(model) else {
            updateStatusMessage()
            return
        }

        setPreservedStatusMessage("Cancelled the \(model.displayName) encoder download. Downloading again starts from the beginning.")
        updateStatusMessage()
    }

    private func failWhisperEncoderDownload(_ model: WhisperModelDescriptor, token: UUID, error: Error) {
        guard activeWhisperEncoderDownloadTokens[model] == token else {
            return
        }

        activeWhisperEncoderDownloadTokens[model] = nil
        whisperEncoderDownloads[model] = nil

        guard isWhisperModelPrepared(model) else {
            updateStatusMessage()
            return
        }

        let message = "Could not download the \(model.displayName) Neural Engine encoder. \(error.localizedDescription)"
        whisperEncoderDownloadErrors[model] = message
        setPreservedStatusMessage(message)
        recordDownloadCompletion(
            ModelDownloadActivity(target: .encoder(model), name: "Whisper \(model.displayName) encoder", title: "\(model.displayName) encoder download failed. Review download.", progress: nil, statusText: "", hasFailed: true),
            kind: .failed,
            message: message
        )
        updateStatusMessage()
    }

    private func activateWhisperEncoder(_ model: WhisperModelDescriptor) async {
        if whisperConfiguration.model == model {
            await whisperService.unloadModel()
        }

        await warmupWhisperEncoder(for: model)
    }

    private func warmupWhisperEncoder(for model: WhisperModelDescriptor) async {
        guard model == whisperConfiguration.model,
              !isWarmingUpWhisperEncoder,
              isWhisperPipelineIdle,
              let inferenceLease = inferenceCoordinator.reserveMaintenance() else {
            return
        }

        isWarmingUpWhisperEncoder = true
        let audioLease = agentVoice?.acquireForeground()
        defer {
            if let audioLease { agentVoice?.releaseForeground(audioLease) }
            inferenceCoordinator.releaseMaintenance(inferenceLease)
            isWarmingUpWhisperEncoder = false
        }

        guard let modelURL = await modelDownloadService.verifiedWhisperModelURL(for: model) else {
            return
        }

        setPreservedStatusMessage("Optimizing \(model.displayName) for the Neural Engine. This only happens once.")
        updateStatusMessage()

        do {
            try await agentVoice?.waitForForegroundResources()
            if needsSequentialInference { try await textRuntime?.retireIdleWorker() }
            let silenceURL = try Self.silentWarmupAudioURL()
            defer {
                try? FileManager.default.removeItem(at: silenceURL)
            }

            var configuration = whisperConfiguration
            configuration.model = model
            try await whisperService.warmUpEncoder(
                audioFileURL: silenceURL,
                modelURL: modelURL,
                configuration: configuration
            )

            resetWhisperIdleTimer()
            setPreservedStatusMessage("The \(model.displayName) Neural Engine encoder is ready.")
        } catch {
            logger.error("Whisper encoder warmup failed: \(error.localizedDescription, privacy: .public)")
            setPreservedStatusMessage("The \(model.displayName) encoder is installed. The first transcription may take longer while it optimizes.")
            resetWhisperIdleTimer()
        }

        updateStatusMessage()
    }

    nonisolated private static func silentWarmupAudioURL() throws -> URL {
        let sampleRate: UInt32 = 16_000
        let dataByteCount: UInt32 = 8_000 * 2
        var wav = Data()
        wav.append(contentsOf: "RIFF".utf8)
        wav.append(littleEndianBytes(36 + dataByteCount))
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        wav.append(littleEndianBytes(UInt32(16)))
        wav.append(littleEndianBytes(UInt16(1)))
        wav.append(littleEndianBytes(UInt16(1)))
        wav.append(littleEndianBytes(sampleRate))
        wav.append(littleEndianBytes(sampleRate * 2))
        wav.append(littleEndianBytes(UInt16(2)))
        wav.append(littleEndianBytes(UInt16(16)))
        wav.append(contentsOf: "data".utf8)
        wav.append(littleEndianBytes(dataByteCount))
        wav.append(Data(repeating: 0, count: Int(dataByteCount)))

        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DictaFlowEncoderWarmup-\(UUID().uuidString).wav", isDirectory: false)
        try wav.write(to: fileURL, options: .atomic)
        return fileURL
    }

    nonisolated private static func littleEndianBytes(_ value: UInt16) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    nonisolated private static func littleEndianBytes(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    private func applyRefinementDownloadEvent(_ event: ModelDownloadEvent, for model: RefinementModelDescriptor, token: UUID) {
        guard activeRefinementDownloadTokens[model] == token, refinementDownloads[model] != nil else {
            return
        }

        switch event {
        case .located:
            break
        case .starting(let expectedBytes):
            refinementDownloads[model] = ModelDownloadProgress(
                progress: nil,
                statusText: formattedModelProgress(bytesWritten: 0, totalBytes: expectedBytes)
            )
        case .downloading(let bytesWritten, let totalBytes):
            let progress: Double?
            if let totalBytes, totalBytes > 0 {
                progress = min(1, max(0, Double(bytesWritten) / Double(totalBytes)))
            } else {
                progress = nil
            }
            refinementDownloads[model] = ModelDownloadProgress(
                progress: progress,
                statusText: formattedModelProgress(bytesWritten: bytesWritten, totalBytes: totalBytes)
            )
        case .finished:
            refinementDownloads[model]?.statusText = "Finishing download"
        }
    }

    private func finishRefinementDownload(_ model: RefinementModelDescriptor, token: UUID) {
        guard activeRefinementDownloadTokens[model] == token else {
            return
        }

        activeRefinementDownloadTokens[model] = nil
        refinementDownloads[model] = nil
        refinementDownloadErrors[model] = nil

        setPreservedStatusMessage("Downloaded \(model.displayName). It is ready for text refinement.")

        refreshInstalledLocalModelFiles()
        recordDownloadCompletion(
            ModelDownloadActivity(target: .refinement(model), name: model.displayName, title: "\(model.displayName) · Downloaded", progress: nil, statusText: "", hasFailed: false),
            kind: .completed,
            message: "\(model.displayName) is ready."
        )

        updateStatusMessage()
    }

    private func discardRefinementDownload(_ model: RefinementModelDescriptor, token: UUID) {
        guard activeRefinementDownloadTokens[model] == token else {
            return
        }

        activeRefinementDownloadTokens[model] = nil
        refinementDownloads[model] = nil
        setPreservedStatusMessage("Cancelled the \(model.displayName) download. The partial file was removed. Downloading again starts from the beginning.")
        updateStatusMessage()
    }

    private func failRefinementDownload(_ model: RefinementModelDescriptor, token: UUID, error: Error) {
        guard activeRefinementDownloadTokens[model] == token else {
            return
        }

        activeRefinementDownloadTokens[model] = nil
        refinementDownloads[model] = nil
        let message = "Could not download \(model.displayName). \(error.localizedDescription)"
        refinementDownloadErrors[model] = message
        setPreservedStatusMessage(message)
        recordDownloadCompletion(
            ModelDownloadActivity(target: .refinement(model), name: model.displayName, title: "\(model.displayName) download failed. Review download.", progress: nil, statusText: "", hasFailed: true),
            kind: .failed,
            message: message
        )
        updateStatusMessage()
    }

    private func formattedModelProgress(bytesWritten: Int64, totalBytes: Int64?) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        let writtenText = formatter.string(fromByteCount: bytesWritten)

        if let totalBytes, totalBytes > 0 {
            let totalText = formatter.string(fromByteCount: totalBytes)
            return "\(writtenText) of \(totalText)"
        }

        return writtenText
    }

    private func totalByteCount(for files: [LocalModelFile]) -> Int64 {
        files.reduce(0) { $0 + $1.byteCount }
    }

    private static func formattedByteCount(_ byteCount: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: byteCount)
    }

    private func unsupportedRefinementModelMessage(for model: RefinementModelDescriptor) -> String {
        if let unsupportedReason = refinementModelSupport(for: model).unsupportedReason {
            return "\(model.displayName) is unavailable on this Mac. \(unsupportedReason) Choose a smaller model."
        }

        return "\(model.displayName) is unavailable on this Mac. Choose a smaller model."
    }

    private var missingRefinementRuntimeStatusText: String {
        #if DEBUG
            return "Install llama.cpp so Omdo can run llama-server for local refinement. Preparing only downloads the selected LLM model."
        #else
            return "Omdo could not find its bundled local refinement runtime. Reinstall Omdo, then try local cleanup again."
        #endif
    }

    private var missingRefinementRuntimeActionMessage: String {
        #if DEBUG
            return "Install llama.cpp so Omdo can run llama-server before preparing LLM refinement."
        #else
            return "Omdo could not find its bundled local refinement runtime. Reinstall Omdo before preparing LLM refinement."
        #endif
    }

    private var missingRefinementRuntimeEnableMessage: String {
        #if DEBUG
            return "Install llama.cpp so Omdo can run llama-server before turning on local refinement."
        #else
            return "Omdo could not find its bundled local refinement runtime. Reinstall Omdo before turning on local refinement."
        #endif
    }

    private var missingRefinementRuntimeDisabledMessage: String {
        #if DEBUG
            return "Refinement was turned off because Omdo could not find llama-server. Install llama.cpp, then turn refinement back on."
        #else
            return "Refinement was turned off because Omdo could not find its bundled local refinement runtime. Reinstall Omdo, then turn refinement back on."
        #endif
    }

    private func persistWhisperConfiguration() {
        settingsStore.saveWhisperConfiguration(whisperConfiguration)
    }

    private func persistRefinementConfiguration() {
        settingsStore.saveRefinementConfiguration(refinementConfiguration)
    }

    private func reloadRefinementPromptText() {
        let promptText = refinementPromptStore.promptTemplate()
        refinementPromptText = promptText
        savedRefinementPromptText = promptText
        isRefinementPromptDirty = false
        hasCustomRefinementPrompt = refinementPromptStore.hasCustomPromptTemplate()
    }

    private func performDictationToggle() async {
        if transcriptionState.isBusy || textInsertionState.isBusy || isHistoryProcessing || history.isMutating {
            return
        }

        switch recordingState {
        case .requestingPermission, .starting, .stopping:
            return
        case .idle:
            await beginRecordingFlow()
        case .recording:
            await finishRecordingFlow()
        }
    }

    private func beginRecordingFlow() async {
        interfaceIssue = nil
        recordingTone = textTone
        recordingVocabulary = vocabularySettings
        let requestedAt = ProcessInfo.processInfo.systemUptime
        recordingFailureMessage = nil
        clearPreservedStatusMessage()
        cancelRecordingStartFeedback()
        stopSoundCues()

        let usesLiquid = whisperConfiguration.recognitionProvider == .liquid
        // Silence agent speech even when recording cannot start (for example,
        // while its recognition model is missing).
        recordingAudioLease = agentVoice?.acquireForeground()
        guard usesLiquid ? agentVoice?.isModelReady == true : isWhisperModelPrepared(whisperConfiguration.model) else {
            releaseRecordingAudioLease()
            isOnboardingPracticeSession = false
            if usesLiquid, agentVoice?.isCheckingSpeechModel == true || agentVoice?.isRestoringLegacyModel == true {
                setPreservedStatusMessage(Self.recordingDuringLiquidCheck,
                                          issueTitle: AgentVoiceCoordinator.checkingSpeechModelText, severity: .information)
                return
            }
            setPreservedStatusMessage("\(whisperConfiguration.speechModelName) is not prepared. Download it before recording.", issueTitle: "Speech model is missing")
            if usesLiquid {
                agentVoiceTab = .general
                showMainWindowPage(.agentVoice)
            } else {
                showSpeechModels(focusing: whisperConfiguration.model)
            }
            return
        }

        pendingInsertionTargetApplication = isOnboardingPracticeSession
            ? nil
            : captureCurrentInsertionTargetApplication()

        recordingRefinementMode = RefinementStyleResolver.effectiveMode(
            for: pendingInsertionTargetApplication?.bundleIdentifier, in: refinementConfiguration).mode

        // Reserve startup before any await so another shortcut cannot start
        // a second recorder and reset the first session's state on failure.
        recordingState = microphonePermissionState == .granted ? .starting : .requestingPermission
        setRecordingOverlaySessionActive(true)
        updateStatusMessage()
        logger.info("Recording start acknowledged in \((ProcessInfo.processInfo.systemUptime - requestedAt) * 1_000, privacy: .public) ms")

        recordingInferenceLease = inferenceCoordinator.beginDictation()
        let permissionState = await permissionService.requestMicrophonePermissionIfNeeded()
        microphonePermissionState = permissionState

        guard permissionState == .granted else {
            releaseRecordingAudioLease()
            recordingState = .idle
            isOnboardingPracticeSession = false
            setRecordingOverlaySessionActive(false)
            updateStatusMessage()
            showSettingsCategory(.permissions)
            return
        }

        do {
            recordingState = .starting
            updateStatusMessage()
            try Task.checkCancellation()
            await history.stopPlayback()
            if historyRetention != .off, !isOnboardingPracticeSession, let historyStore {
                do {
                    activeHistoryCapture = try await historyStore.prepareCapture(retention: historyRetention)
                } catch { history.report(error) }
            }
            try Task.checkCancellation()
            if let activeHistoryCapture {
                try await audioRecorderService.prepareRecording(at: activeHistoryCapture.fileURL)
            } else {
                try await audioRecorderService.prepareRecording()
            }
            try Task.checkCancellation()
            let fileURL = try await audioRecorderService.startRecording()
            try Task.checkCancellation()
            recordingState = .recording(startedAt: Date(), fileURL: fileURL)
            setRecordingOverlaySessionActive(true)
            startRecordingMetering()
            beginRecordingStartFeedback()
            logger.info("Recording ready in \((ProcessInfo.processInfo.systemUptime - requestedAt) * 1_000, privacy: .public) ms")
            resetWhisperIdleTimer()
            if !usesLiquid {
                prewarmWhisperModel()
                if !needsSequentialInference { prewarmRefinementModel(duringRecording: true) }
            }
            updateStatusMessage()
        } catch {
            defer { releaseRecordingAudioLease() }
            do {
                try await audioRecorderService.discardRecording()
            } catch AudioRecorderServiceError.notRecording {
                // Preparation may fail before creating a recorder.
            } catch {
                logger.error("Could not discard prepared recording: \(error.localizedDescription, privacy: .public)")
            }
            await discardHistoryCapture()
            await restoreRecordingPlaybackAdjustment()
            stopRecordingMetering()
            recordingState = .idle
            isOnboardingPracticeSession = false
            setRecordingOverlaySessionActive(false)
            pendingInsertionTargetApplication = nil
            if error is CancellationError {
                setPreservedStatusMessage("Recording cancelled.")
                updateStatusMessage()
                return
            }
            reportRecordingFailure("Could not start recording. \(error.localizedDescription)")
        }
    }

    private func finishRecordingFlow() async {
        defer { releaseRecordingAudioLease() }
        recordingState = .stopping
        let startFeedbackTask = cancelRecordingStartFeedback()
        stopRecordingMetering()
        updateStatusMessage()

        do {
            if let id = activeHistoryCapture?.id {
                do { try await historyStore?.markFinishing(id) }
                catch { history.report(error) }
            }
            var capture = try await audioRecorderService.stopRecording()
            let historyID = activeHistoryCapture?.id
            if let historyID, let historyStore {
                do {
                    let url = try await historyStore.finishCapture(historyID, capture: capture)
                    capture = DictationCapture(fileURL: url, duration: capture.duration, capturedAt: capture.capturedAt)
                } catch {
                    history.report(error)
                    if let url = try? await historyStore.captureURL(historyID) {
                        capture = DictationCapture(fileURL: url, duration: capture.duration, capturedAt: capture.capturedAt)
                    }
                }
            }
            activeHistoryCapture = nil
            await finishRecordingFeedback(startFeedbackTask)
            playSoundCue(.stopRecording)
            lastCapture = capture
            microphonePermissionState = permissionService.currentMicrophonePermissionStatus()
            recordingState = .idle
            updateStatusMessage()
            await transcribe(capture: capture, historyID: historyID, tone: recordingTone, refinementMode: recordingRefinementMode, vocabulary: recordingVocabulary)
            if let historyID { await historyStore?.releaseAudio(historyID) }
            await history.refresh()
        } catch {
            await discardHistoryCapture()
            await finishRecordingFeedback(startFeedbackTask)
            stopRecordingMetering()
            recordingState = .idle
            isOnboardingPracticeSession = false
            setRecordingOverlaySessionActive(false)
            reportRecordingFailure("Could not stop recording cleanly. \(error.localizedDescription)")
        }
    }

    private func releaseRecordingAudioLease() {
        if let recordingAudioLease { agentVoice?.releaseForeground(recordingAudioLease) }
        recordingAudioLease = nil
        if let recordingInferenceLease { inferenceCoordinator.endDictation(recordingInferenceLease) }
        recordingInferenceLease = nil
    }

    private func beginRecordingStartFeedback() {
        let generation = soundCuePlaybackGeneration
        recordingStartFeedbackTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            await playSoundCueAndWait(.startRecording, generation: generation)
            guard !Task.isCancelled, recordingState.isRecording else { return }
            await beginRecordingPlaybackAdjustment()
        }
    }

    @discardableResult
    private func cancelRecordingStartFeedback() -> Task<Void, Never>? {
        let task = recordingStartFeedbackTask
        recordingStartFeedbackTask = nil
        task?.cancel()
        return task
    }

    private func finishRecordingFeedback(_ startFeedbackTask: Task<Void, Never>?) async {
        stopSoundCues()
        // A cancelled task may still have a volume change in flight. Wait for
        // it before restoring volume so a late change cannot lower it again.
        await startFeedbackTask?.value
        await restoreRecordingPlaybackAdjustment()
    }

    private func beginRecordingPlaybackAdjustment() async {
        guard recordingPlaybackBehavior == .lowerSystemVolume else {
            return
        }

        do {
            try await audioOutputVolumeService.beginDucking()
        } catch {
            logger.error("Could not lower system output volume: \(error.localizedDescription, privacy: .public)")
            setPreservedStatusMessage("Could not lower system output volume. Recording will continue at its current volume.", issueTitle: "Could not lower audio volume")
        }
    }

    private func restoreRecordingPlaybackAdjustment() async {
        do {
            try await audioOutputVolumeService.restoreDucking()
        } catch {
            logger.error("Could not restore system output volume: \(error.localizedDescription, privacy: .public)")
            setPreservedStatusMessage("Could not restore the system output volume automatically. Check your Mac's sound volume.", issueTitle: "Check audio volume")
        }
    }

    private func restoreRecordingPlaybackAdjustmentForTermination() {
        do {
            try audioOutputVolumeService.restoreDuckingForTermination()
        } catch {
            logger.error("Could not restore system output volume during termination: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func startRecordingMetering() {
        stopRecordingMetering(resetLevel: false)
        recordingAudioLevel = audioRecorderService.currentPowerLevel

        let timer = Timer(timeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }

                if let error = self.audioRecorderService.recordingError {
                    await self.handleRecordingFailure(error)
                    return
                }
                self.recordingAudioLevel = self.audioRecorderService.currentPowerLevel
            }
        }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        recordingMeterTimer = timer
    }

    private func handleRecordingFailure(_ error: Error) async {
        guard recordingState.isRecording else { return }
        defer { releaseRecordingAudioLease() }
        recordingState = .stopping
        let feedbackTask = cancelRecordingStartFeedback()
        stopRecordingMetering()
        do {
            try await audioRecorderService.discardRecording()
        } catch {
            logger.error("Could not discard interrupted recording: \(error.localizedDescription)")
        }
        await discardHistoryCapture()
        await finishRecordingFeedback(feedbackTask)
        recordingState = .idle
        pendingInsertionTargetApplication = nil
        isOnboardingPracticeSession = false
        setRecordingOverlaySessionActive(false)
        reportRecordingFailure("Recording stopped. \(error.localizedDescription)")
    }

    func dismissRecordingFailure() {
        recordingFailureMessage = nil
    }

    private func reportRecordingFailure(_ message: String) {
        logger.error("\(message, privacy: .public)")
        recordingFailureMessage = message
        setPreservedStatusMessage(message)
        showMainWindow()
    }

    private func stopRecordingMetering(resetLevel: Bool = true) {
        recordingMeterTimer?.invalidate()
        recordingMeterTimer = nil

        if resetLevel {
            recordingAudioLevel = 0
        }
    }

    private var isWhisperPipelineIdle: Bool {
        recordingState == .idle && !transcriptionState.isBusy && !textInsertionState.isBusy && !isWarmingUpWhisperEncoder
    }

    private func observeInferenceMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let event = self.inferenceMemoryPressure?.data else { return }
                let critical = event.contains(.critical)
                let evictIdle = critical || event.contains(.warning)
                self.inferencePressureRevision += 1
                let revision = self.inferencePressureRevision
                self.inferenceCoordinator.updateMemoryPressure(critical: critical)
                Task {
                    await self.textRuntime?.updateMemoryPressure(critical: critical, evictIdle: evictIdle, revision: revision)
                    if evictIdle, revision == self.inferencePressureRevision,
                       self.inferenceCoordinator.foreground.isEmpty, self.isWhisperPipelineIdle {
                        await self.whisperService.unloadModel()
                    }
                }
            }
        }
        inferenceMemoryPressure = source
        source.resume()
    }

    private func resetWhisperIdleTimer() {
        cancelWhisperIdleTimer()

        let timer = Timer(timeInterval: whisperIdleEvictionInterval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.evictIdleWhisperModel()
            }
        }
        timer.tolerance = min(60, whisperIdleEvictionInterval / 10)
        RunLoop.main.add(timer, forMode: .common)
        whisperIdleEvictionTimer = timer
    }

    private func cancelWhisperIdleTimer() {
        whisperIdleEvictionTimer?.invalidate()
        whisperIdleEvictionTimer = nil
    }

    private func evictIdleWhisperModel() async {
        whisperIdleEvictionTimer = nil

        guard isWhisperPipelineIdle else {
            resetWhisperIdleTimer()
            return
        }

        await whisperService.unloadModel()
    }

    private func prewarmWhisperModel() {
        guard whisperConfiguration.recognitionProvider == .whisper else { return }
        let model = whisperConfiguration.model
        guard modelDownloadService.isWhisperModelPrepared(model) else {
            return
        }

        let modelURL = modelDownloadService.modelsDirectoryURL.appendingPathComponent(model.filename, isDirectory: false)
        Task { [weak self, whisperService, logger] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, self.recordingState.isRecording, self.whisperConfiguration.model == model else {
                return
            }

            do {
                try await self.agentVoice?.waitForForegroundResources()
                if self.needsSequentialInference { try await self.textRuntime?.retireForSpeech() }
                try Task.checkCancellation()
                guard self.recordingState.isRecording else { return }
                try await whisperService.prepare(modelURL: modelURL)
            } catch {
                logger.error("Whisper prewarm failed, transcription will load on demand: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func setRecordingOverlaySessionActive(_ isActive: Bool) {
        guard isRecordingOverlaySessionActive != isActive else {
            return
        }

        isRecordingOverlaySessionActive = isActive
        updateRecordingOverlay()
    }

    private func updateRecordingOverlay() {
        recordingOverlayRouter?.updateOverlay(
            recordingOverlayPresentation,
            cancelAction: { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.cancelRecording()
                }
            }
        )
    }

    private var recordingOverlayPresentation: RecordingOverlayPresentation? {
        guard isRecordingOverlaySessionActive else {
            return nil
        }

        switch recordingState {
        case .requestingPermission:
            return RecordingOverlayPresentation(
                phase: .requestingPermission,
                title: "Microphone Access",
                detail: "Waiting for permission",
                audioLevel: 0
            )
        case .starting:
            return RecordingOverlayPresentation(
                phase: .starting,
                title: "Starting…",
                detail: "Preparing microphone",
                audioLevel: 0
            )
        case .recording:
            return RecordingOverlayPresentation(
                phase: .recording,
                title: "Recording",
                detail: refinementConfiguration.isEnabled ? recordingRefinementMode.title : "Press again to stop",
                audioLevel: recordingAudioLevel
            )
        case .stopping:
            return RecordingOverlayPresentation(
                phase: .transcribing,
                title: "Transcribing",
                detail: "Preparing local audio",
                audioLevel: 0
            )
        case .idle:
            break
        }

        switch transcriptionState {
        case .idle:
            break
        case .transcribing(let model):
            return RecordingOverlayPresentation(
                phase: .transcribing,
                title: "Transcribing",
                detail: "\(model.displayName) locally",
                audioLevel: 0
            )
        case .transcribingLiquid:
            return RecordingOverlayPresentation(phase: .transcribing, title: "Transcribing", detail: "Liquid audio locally", audioLevel: 0)
        case .refining(let model):
            return RecordingOverlayPresentation(
                phase: .refining,
                title: "Refining",
                detail: "\(model.displayName) locally",
                audioLevel: 0
            )
        }

        switch textInsertionState {
        case .idle:
            return RecordingOverlayPresentation(
                phase: .transcribing,
                title: "Transcribing",
                detail: "Preparing the next step",
                audioLevel: 0
            )
        case .requestingAccessibilityPermission(let targetApplicationName):
            return RecordingOverlayPresentation(
                phase: .requestingAccessibilityPermission,
                title: "Accessibility Access",
                detail: "Needed for \(targetApplicationName ?? "the target app")",
                audioLevel: 0
            )
        case .inserting(let targetApplicationName):
            return RecordingOverlayPresentation(
                phase: .inserting,
                title: "Inserting Text",
                detail: targetApplicationName ?? "Focused app",
                audioLevel: 0
            )
        }
    }

    /// Retries a retained recording with Whisper without inserting, keeping it on empty output.
    func retryRetainedCapture(_ capture: DictationCapture) {
        guard retainedCaptures.contains(capture), !whisperSettingsLocked, dictationToggleTask == nil else { return }
        var configuration = whisperConfiguration
        configuration.recognitionProvider = .whisper
        transcriptionState = .transcribing(configuration.model)
        dictationToggleTask = Task { [weak self] in
            guard let self else { return }
            defer { dictationToggleTask = nil }
            await transcribe(capture: capture, insertResult: false, configuration: configuration,
                             vocabulary: vocabularySettings, retainOnFailure: true)
        }
    }

    /// Deletes a retained recording from temporary storage and drops it from the retry list.
    func discardRetainedCapture(_ capture: DictationCapture) {
        guard retainedCaptures.contains(capture), !whisperSettingsLocked else { return }
        removeTemporaryCapture(capture, shouldSurfaceFailure: true)
    }

    /// Transcribes a capture, then records history and inserts or saves the result.
    /// When `retainOnFailure` is set, the recording is kept for retry unless transcription fully succeeds.
    private func transcribe(capture: DictationCapture, historyID: UUID? = nil, insertResult: Bool = true, configuration override: WhisperConfiguration? = nil, tone: TextTone? = nil, refinementMode: RefinementMode? = nil, vocabulary: VocabularySettings? = nil, retainOnFailure: Bool = false) async {
        let audioLease = agentVoice?.acquireForeground()
        defer { if let audioLease { agentVoice?.releaseForeground(audioLease) } }
        let inferenceLease = inferenceCoordinator.beginDictation()
        defer { inferenceCoordinator.endDictation(inferenceLease) }
        let configuration = override ?? whisperConfiguration
        let selectedTone = tone ?? textTone
        let vocabularySnapshot = vocabulary ?? recordingVocabulary
        var historyAttempt: UUID?
        if let historyID, let historyStore {
            do { historyAttempt = try await historyStore.startTranscription(historyID, configuration: configuration) }
            catch { history.report(error) }
        }
        var shouldSurfaceCleanupFailure = false
        var keepCapture = retainOnFailure
        defer {
            if keepCapture, !isTerminating, isTemporaryCapture(capture) {
                if !retainedCaptures.contains(capture) { retainedCaptures.append(capture) }
            } else {
                removeTemporaryCapture(capture, shouldSurfaceFailure: shouldSurfaceCleanupFailure)
            }
        }

        let model = configuration.model
        transcriptionState = configuration.recognitionProvider == .liquid ? .transcribingLiquid : .transcribing(model)
        updateStatusMessage()

        let modelURL = configuration.recognitionProvider == .whisper ? await modelDownloadService.verifiedWhisperModelURL(for: model) : nil
        guard configuration.recognitionProvider == .liquid || modelURL != nil else {
            if let historyAttempt {
                do { try await historyStore?.finishTranscription(historyAttempt, result: nil, error: "The selected Whisper model is not prepared.") }
                catch { history.report(error) }
            }
            playSoundCue(.error)
            transcriptionState = .idle
            isOnboardingPracticeSession = false
            setRecordingOverlaySessionActive(false)
            setPreservedStatusMessage("\(model.displayName) is not prepared. Open Transcription and download it before recording.", issueTitle: "Speech model is missing")
            showSpeechModels(focusing: model)
            await whisperService.unloadModel()
            resetWhisperIdleTimer()
            return
        }

        do {
            do {
                try await agentVoice?.waitForForegroundResources()
                if configuration.recognitionProvider == .liquid || needsSequentialInference {
                    try await textRuntime?.retireForSpeech()
                }
            } catch { keepCapture = true; throw error }
            var transcription: WhisperTranscriptionResult
            if configuration.recognitionProvider == .liquid {
                guard let agentVoice else { throw VoiceError.unavailable("Liquid audio is unavailable.") }
                await whisperService.unloadModel()
                try Task.checkCancellation()
                transcription = try await agentVoice.recognize(capture.fileURL, configuration: configuration)
            } else {
                transcription = try await whisperService.transcribe(audioFileURL: capture.fileURL, modelURL: modelURL!, configuration: configuration)
            }
            if retainOnFailure, transcription.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw VoiceError.unavailable("Whisper did not detect speech. The recording is still available to retry or discard.")
            }

            transcription.toneFormatting = TextToneFormatter.format(
                transcription.text, tone: selectedTone,
                isEnglish: transcription.taskMode == .translateToEnglish || transcription.detectedLanguageCode == "en",
                protectedTerms: configuration.customVocabulary)
            transcription.vocabularyReplacement = applyVocabularyReplacements(
                to: transcription.toneFormatting?.text ?? transcription.text,
                rules: vocabularySnapshot.enabledRules)
            if let attempt = historyAttempt {
                do { try await historyStore?.finishTranscription(attempt, result: transcription, error: nil) }
                catch { history.report(error); historyAttempt = nil }
            }
            lastTranscription = transcription
            if !retainOnFailure { retainedCaptureRetryText = nil }
            clearPreservedStatusMessage()
            let insertionTranscription = await refinedTranscriptionIfNeeded(transcription, historyTranscriptionID: historyAttempt, protectedTerms: configuration.customVocabulary, mode: refinementMode, replacementRules: vocabularySnapshot.enabledRules)
            guard !isTerminating else { return }
            if retainOnFailure, insertionTranscription.insertionText.isEmpty {
                throw VoiceError.unavailable("The retry produced no text. The recording is still available to retry or discard.")
            }
            keepCapture = false

            if isOnboardingPracticeSession {
                let practiceText = insertionTranscription.insertionText
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                onboardingPracticeResult = practiceText.isEmpty
                    ? .noSpeech
                    : .transcription(practiceText)
                transcriptionState = .idle
                pendingInsertionTargetApplication = nil
                isOnboardingPracticeSession = false
                setRecordingOverlaySessionActive(false)
                clearPreservedStatusMessage()
                updateStatusMessage()
                shouldSurfaceCleanupFailure = true
                resetWhisperIdleTimer()
                return
            }

            if insertResult {
                await insert(transcription: insertionTranscription, targetApplication: pendingInsertionTargetApplication)
            } else {
                transcriptionState = .idle
                setRecordingOverlaySessionActive(false)
                if historyID != nil {
                    setPreservedStatusMessage("New transcription saved to history. Review it before inserting.")
                } else {
                    lastTranscription = insertionTranscription
                    retainedCaptureRetryText = insertionTranscription.insertionText
                    setPreservedStatusMessage("Recording transcribed with Whisper. You can copy the result.")
                }
                resetWhisperIdleTimer()
            }
            shouldSurfaceCleanupFailure = true
        } catch {
            if let voice = error as? VoiceError {
                switch voice {
                case .inputTooLong, .liquidModelUnavailable, .transcriptionTimedOut: keepCapture = true
                case .unavailable:
                    // Any failed Liquid transcription keeps its recording: a later chunk can fail
                    // after earlier chunks succeeded, and the user must not have to dictate again.
                    // Cancellation throws CancellationError rather than VoiceError, so deliberate
                    // cancellation still cleans up, and termination is guarded in the defer above.
                    if configuration.recognitionProvider == .liquid { keepCapture = true }
                }
            }
            if let historyAttempt {
                do { try await historyStore?.finishTranscription(historyAttempt, result: nil, error: error.localizedDescription) }
                catch { history.report(error) }
            }
            transcriptionState = .idle
            isOnboardingPracticeSession = false
            setRecordingOverlaySessionActive(false)
            setPreservedStatusMessage("Could not transcribe the recording locally. \(error.localizedDescription)", issueTitle: historyID == nil ? "Transcription failed" : nil)
            if !insertResult, historyID != nil { history.report(error) }
            playSoundCue(.error)
            showMainWindowPage(insertResult || historyID == nil ? .dictation : .history)
            resetWhisperIdleTimer()
        }
    }

    /// Checks whether a capture lives under DictaFlow's temporary recordings directory.
    private func isTemporaryCapture(_ capture: DictationCapture) -> Bool {
        let recordingsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DictaFlowRecordings", isDirectory: true)
            .standardizedFileURL
        return capture.fileURL.standardizedFileURL.path.hasPrefix(recordingsDirectory.path + "/")
    }

    /// Deletes a temporary recording, tolerating files already removed outside the app.
    private func removeTemporaryCapture(_ capture: DictationCapture, shouldSurfaceFailure: Bool) {
        guard isTemporaryCapture(capture) else { return }
        let captureURL = capture.fileURL.standardizedFileURL
        do {
            try FileManager.default.removeItem(at: captureURL)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            // A recording removed outside DictaFlow no longer needs recovery.
        } catch {
            logger.error(
                "Could not delete temporary recording \(captureURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            if shouldSurfaceFailure {
                setPreservedStatusMessage("Omdo could not delete its temporary recording. Check the temporary recordings folder if you need to remove it manually.", issueTitle: "Could not remove temporary audio")
                updateStatusMessage()
            }
            return
        }

        retainedCaptures.removeAll { $0.fileURL == capture.fileURL }
        if lastCapture?.fileURL == capture.fileURL {
            lastCapture = nil
        }
    }

    private func refinedTranscriptionIfNeeded(_ transcription: WhisperTranscriptionResult, historyTranscriptionID: UUID? = nil, forceEnabled: Bool = false, protectedTerms: [String] = [], mode: RefinementMode? = nil, replacementRules: [VocabularyReplacementRule] = []) async -> WhisperTranscriptionResult {
        let audioLease = agentVoice?.acquireForeground()
        defer { if let audioLease { agentVoice?.releaseForeground(audioLease) } }
        guard !isTerminating, refinementConfiguration.isEnabled || forceEnabled else {
            return transcription
        }

        guard !transcription.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            var skippedTranscription = transcription
            skippedTranscription.refinementStatus = .skipped(reason: "No speech was detected.")
            lastTranscription = skippedTranscription
            return skippedTranscription
        }

        let model = refinementConfiguration.model

        guard isSelectedRefinementModelPrepared else {
            var skippedTranscription = transcription
            skippedTranscription.refinementStatus = .skipped(reason: "Download \(model.displayName) in Dictation > Refinement.")
            lastTranscription = skippedTranscription
            playSoundCue(.error)
            return skippedTranscription
        }

        guard isRefinementModelSupported(model) else {
            let message = unsupportedRefinementModelMessage(for: model)
            var skippedTranscription = transcription
            skippedTranscription.refinementStatus = .skipped(reason: message)
            lastTranscription = skippedTranscription
            setPreservedStatusMessage("Could not refine the transcript locally, so Omdo will use the transcript with your selected tone. \(message)", issueTitle: "Refinement was skipped")
            playSoundCue(.error)
            showMainWindow()
            updateStatusMessage()
            return skippedTranscription
        }

        transcriptionState = .refining(model)
        updateStatusMessage()

        var configuration = refinementConfiguration
        if forceEnabled { configuration.isEnabled = true }
        configuration.mode = mode ?? configuration.mode
        let prompt = savedRefinementPromptTemplate(for: configuration.mode)
        let effectivePrompt = RefinementPromptTemplate.renderedInstructions(from: prompt, whisperTaskMode: transcription.taskMode)
        if needsSequentialInference { await whisperService.unloadModel() }
        prewarmRefinementModel(forceEnabled: forceEnabled)
        // Persistence yields to the preparation task. Keep its result even if
        // preparation finishes and clears the coordinator's in-flight handle.
        let preparation = refinementPreparationTask
        var historyAttempt: UUID?
        if let historyTranscriptionID, let historyStore {
            do { historyAttempt = try await historyStore.startRefinement(historyTranscriptionID, configuration: configuration, prompt: effectivePrompt) }
            catch { history.report(error) }
        }
        do {
            guard let preparation else {
                throw TranscriptRefinementServiceError.failedToRun("Download \(model.displayName) in Dictation > Refinement.")
            }
            let modelURL = try await preparation.value
            guard !isTerminating else { return transcription }
            try await agentVoice?.waitForForegroundResources()
            var refinement = try await transcriptRefinementService.refine(
                transcript: transcription.text,
                whisperTaskMode: transcription.taskMode,
                modelURL: modelURL,
                configuration: configuration,
                promptTemplate: prompt
            )

            refinement.toneFormatting = TextToneFormatter.format(
                refinement.refinedText, tone: transcription.toneFormatting?.tone ?? textTone,
                isEnglish: transcription.taskMode == .translateToEnglish || transcription.detectedLanguageCode == "en",
                protectedTerms: protectedTerms)
            refinement.vocabularyReplacement = applyVocabularyReplacements(
                to: refinement.toneFormatting?.text ?? refinement.refinedText,
                rules: replacementRules)
            if let historyAttempt {
                do { try await historyStore?.finishRefinement(historyAttempt, result: refinement, error: nil) }
                catch { history.report(error) }
            }
            var refinedTranscription = transcription
            refinedTranscription.refinement = refinement
            refinedTranscription.refinementStatus = .succeeded(
                model: refinement.model,
                mode: refinement.mode,
                completedAt: refinement.completedAt
            )
            lastTranscription = refinedTranscription
            clearPreservedStatusMessage()
            updateStatusMessage()
            return refinedTranscription
        } catch {
            if let historyAttempt {
                do { try await historyStore?.finishRefinement(historyAttempt, result: nil, error: error.localizedDescription) }
                catch { history.report(error) }
            }
            guard !isTerminating else { return transcription }
            if forceEnabled { history.report(error) }
            let message = "Could not refine the transcript locally, so Omdo will use the transcript with your selected tone. \(error.localizedDescription)"
            var failedTranscription = transcription
            failedTranscription.refinementStatus = .failed(
                model: model,
                errorMessage: error.localizedDescription,
                completedAt: Date()
            )
            lastTranscription = failedTranscription
            setPreservedStatusMessage(message, issueTitle: "Refinement failed")
            playSoundCue(.error)
            localNotificationService.show(
                title: "Omdo refinement failed",
                body: "Using the transcript with your selected tone instead."
            )
            if !(error is LocalInferenceError) {
                showMainWindowPage(forceEnabled ? .history : .dictation)
            }
            updateStatusMessage()
            return failedTranscription
        }
    }

    private func insert(transcription: WhisperTranscriptionResult, targetApplication: InsertionTargetApplication?) async {
        let text = transcription.insertionText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            transcriptionState = .idle
            pendingInsertionTargetApplication = nil
            setRecordingOverlaySessionActive(false)
            setPreservedStatusMessage("No speech was detected, so there was nothing to insert.", issueTitle: "No speech detected", severity: .information)
            showMainWindow()
            resetWhisperIdleTimer()
            return
        }

        let resolvedTargetApplication = targetApplication ?? captureCurrentInsertionTargetApplication()
        let targetApplicationName = resolvedTargetApplication?.displayName

        ensureAccessibilityPermissionForInsertion(targetApplicationName: targetApplicationName)
        let canAttemptAutomaticInsertion = accessibilityPermissionState == .granted

        // Publish insertion before clearing the preceding pipeline phase so the
        // overlay never renders its transient all-idle fallback between phases.
        textInsertionState = .inserting(targetApplicationName: targetApplicationName)
        transcriptionState = .idle
        updateStatusMessage()

        let insertionResult = await textInsertionService.insertText(
            text,
            targetApplication: resolvedTargetApplication,
            allowAccessibilityFeatures: canAttemptAutomaticInsertion
        )

        lastTextInsertion = insertionResult
        setRecordingOverlaySessionActive(false)
        textInsertionState = .idle
        pendingInsertionTargetApplication = nil

        if insertionResult.method == .copyPanel, !canAttemptAutomaticInsertion {
            setPreservedStatusMessage("Accessibility access is required for automatic insertion. The latest transcript was copied to the clipboard.")
        } else {
            clearPreservedStatusMessage()
        }

        if insertionResult.method == .copyPanel {
            playSoundCue(.error)
        }

        updateStatusMessage()
        resetWhisperIdleTimer()
    }

    private func ensureAccessibilityPermissionForInsertion(targetApplicationName: String?) {
        accessibilityPermissionState = resolvedAccessibilityPermissionState()

        guard accessibilityPermissionState == .undetermined else {
            return
        }

        textInsertionState = .requestingAccessibilityPermission(targetApplicationName: targetApplicationName)
        updateStatusMessage()
        settingsStore.markAccessibilityPermissionRequested()
        _ = permissionService.requestAccessibilityPermission()
        accessibilityPermissionState = resolvedAccessibilityPermissionState()
    }

    private func resolvedAccessibilityPermissionState() -> AccessibilityPermissionState {
        AccessibilityPermissionState(
            isGranted: permissionService.isAccessibilityPermissionGranted(),
            hasRequestedBefore: settingsStore.hasRequestedAccessibilityPermission
        )
    }

    private func setPreservedStatusMessage(_ message: String, issueTitle: String? = nil, severity: InterfaceIssue.Severity = .error) {
        preservedStatusMessage = message
        statusMessage = message
        if let issueTitle { interfaceIssue = InterfaceIssue(title: issueTitle, message: message, severity: severity) }
    }

    private func clearPreservedStatusMessage() {
        preservedStatusMessage = nil
    }

    private var installedAppVersion: AppVersion? {
        guard
            let versionValue = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        else {
            return nil
        }

        return AppVersion(versionValue)
    }

    private func restoreCachedAvailableUpdate() {
        guard
            let installedAppVersion,
            let cachedAvailableUpdate = settingsStore.cachedAvailableUpdate,
            cachedAvailableUpdate.hasTrustedReleasePageURL,
            cachedAvailableUpdate.version > installedAppVersion
        else {
            availableUpdate = nil
            return
        }

        availableUpdate = cachedAvailableUpdate
    }

    private func checkForUpdatesIfNeeded() {
        guard automaticallyChecksForUpdates, !isCheckingForUpdates else {
            return
        }

        if let lastUpdateCheckDate = settingsStore.lastUpdateCheckDate {
            let elapsedTime = Date().timeIntervalSince(lastUpdateCheckDate)
            if elapsedTime >= 0, elapsedTime < Self.automaticUpdateCheckInterval {
                return
            }
        }

        performUpdateCheck(userInitiated: false)
    }

    private func performUpdateCheck(userInitiated: Bool) {
        guard !isCheckingForUpdates else {
            return
        }

        guard let installedAppVersion else {
            if userInitiated {
                updateCheckMessage = "Omdo could not read its installed version."
            }
            return
        }

        isCheckingForUpdates = true
        let checkDate = Date()
        settingsStore.saveUpdateCheck(date: checkDate, availableUpdate: availableUpdate)
        if userInitiated {
            updateCheckMessage = nil
        }

        Task { [weak self] in
            guard let self else {
                return
            }

            defer {
                self.isCheckingForUpdates = false
            }

            do {
                let latestRelease = try await self.appUpdateService.latestRelease()
                let newerRelease = latestRelease.version > installedAppVersion ? latestRelease : nil

                self.availableUpdate = newerRelease
                self.settingsStore.saveUpdateCheck(date: checkDate, availableUpdate: newerRelease)

                if userInitiated {
                    self.updateCheckMessage = newerRelease == nil
                        ? "Omdo is up to date."
                        : nil
                } else {
                    self.updateCheckMessage = nil
                }
            } catch AppUpdateCheckError.noPublishedRelease {
                self.availableUpdate = nil
                self.settingsStore.saveUpdateCheck(date: checkDate, availableUpdate: nil)

                if userInitiated {
                    self.updateCheckMessage = AppUpdateCheckError.noPublishedRelease.localizedDescription
                } else {
                    self.updateCheckMessage = nil
                }
            } catch {
                if userInitiated {
                    self.updateCheckMessage = "Could not check for updates. \(error.localizedDescription)"
                }
            }
        }
    }

    private func configureWorkspaceObservers() {
        NotificationCenter.default
            .publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.refreshMicrophonePermissionStatus()
                self?.refreshAccessibilityPermissionStatus()
                self?.scheduleDownloadCompletionDismissal(assumingActive: true)
            }
            .store(in: &workspaceObservers)

        NotificationCenter.default
            .publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in
                self?.pauseDownloadCompletionDismissal()
            }
            .store(in: &workspaceObservers)

        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .compactMap { notification in
                notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            }
            .compactMap(Self.makeInsertionTargetApplication(from:))
            .sink { [weak self] targetApplication in
                self?.lastKnownExternalTargetApplication = targetApplication
            }
            .store(in: &workspaceObservers)
    }

    private func captureCurrentInsertionTargetApplication() -> InsertionTargetApplication? {
        if let currentTargetApplication = Self.makeInsertionTargetApplication(from: NSWorkspace.shared.frontmostApplication) {
            lastKnownExternalTargetApplication = currentTargetApplication
            return currentTargetApplication
        }

        return lastKnownExternalTargetApplication
    }

    private static func makeInsertionTargetApplication(from application: NSRunningApplication?) -> InsertionTargetApplication? {
        guard let application else {
            return nil
        }

        guard application.activationPolicy == .regular else {
            return nil
        }

        guard application.bundleIdentifier != Bundle.main.bundleIdentifier else {
            return nil
        }

        return InsertionTargetApplication(
            bundleIdentifier: application.bundleIdentifier,
            localizedName: application.localizedName,
            processIdentifier: application.processIdentifier
        )
    }

    private func updateStatusMessage() {
        switch recordingState {
        case .requestingPermission:
            statusMessage = "Omdo is requesting microphone access before starting local dictation."
            return
        case .starting:
            statusMessage = "Preparing the microphone before recording."
            return
        case .recording:
            statusMessage = (refinementConfiguration.isEnabled ? "\(recordingRefinementMode.title). " : "") + "Recording locally to a temporary file. Press \(hotkeyDisplayText) again to stop."
            return
        case .stopping:
            statusMessage = "Stopping recording and finalizing the temporary audio file."
            return
        case .idle:
            break
        }

        switch transcriptionState {
        case .idle:
            break
        case .transcribing(let model):
            statusMessage = "Running local \(model.displayName) Whisper transcription on the last recorded clip."
            return
        case .transcribingLiquid:
            statusMessage = "Running local Liquid audio transcription on the last recorded clip."
            return
        case .refining(let model):
            statusMessage = "Refining the latest transcript locally with \(model.displayName)."
            return
        }

        switch textInsertionState {
        case .idle:
            break
        case .requestingAccessibilityPermission(let targetApplicationName):
            statusMessage = "Omdo is requesting Accessibility permission before inserting into \(targetApplicationName ?? "the target app")."
            return
        case .inserting(let targetApplicationName):
            statusMessage = "Inserting the latest transcript into \(targetApplicationName ?? "the focused app")."
            return
        }

        if isEditingGlobalShortcut {
            statusMessage = globalShortcutEditingMessage ?? "Press a shortcut to change the global recording shortcut. Press Escape to cancel."
            return
        }

        if isRefinementServerPreparing {
            statusMessage = "Starting local LLM refinement with \(refinementConfiguration.model.displayName)."
            return
        }

        if let preservedStatusMessage {
            statusMessage = preservedStatusMessage
            return
        }

        if microphonePermissionState == .denied || microphonePermissionState == .restricted {
            statusMessage = microphonePermissionState.detailText
            return
        }

        if let lastTextInsertion {
            if lastTextInsertion.method == .copyPanel, accessibilityPermissionState != .granted {
                statusMessage = "Accessibility access is still required for automatic insertion. The latest transcript was copied for manual paste."
            } else {
                statusMessage = lastTextInsertion.summaryText
            }
            return
        }

        if accessibilityPermissionState == .denied {
            statusMessage = accessibilityPermissionState.detailText
            return
        }

        if let lastTranscription, !lastTranscription.insertionText.isEmpty {
            if lastTranscription.refinement != nil {
                statusMessage = "Last transcription was refined locally and is ready for insertion."
            } else {
                statusMessage = "Last transcription finished at \(lastTranscription.completedAt.formatted(date: .omitted, time: .standard)) and is ready for insertion."
            }
            return
        }

        if let lastCapture {
            statusMessage = "Last capture saved to \(lastCapture.fileURL.path) and is ready for local Whisper transcription."
            return
        }

        if !isHotkeyRegistered {
            statusMessage = "Omdo could not register the global shortcut. Open the app window to troubleshoot."
            return
        }

        if isMainWindowVisible {
            statusMessage = "Window is active. Press \(hotkeyDisplayText) or use the button below to start a local recording."
            return
        }

        switch launchExperience {
        case .firstLaunch where onboardingPresentation != nil:
            statusMessage = "First-launch session. Open Dictation to prepare a Whisper model for offline use."
        case .firstLaunch, .returningUser:
            statusMessage = "Omdo is ready in the menu bar. Press \(hotkeyDisplayText) to start recording."
        }
    }
}
