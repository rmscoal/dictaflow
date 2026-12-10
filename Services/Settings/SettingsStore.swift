import Foundation

protocol SettingsStoreProtocol: AnyObject {
    var textTone: TextTone { get }
    func saveTextTone(_ tone: TextTone)
    var historyRetention: HistoryRetention { get }
    func saveHistoryRetention(_ retention: HistoryRetention)
    var voiceHistoryRetention: VoiceHistoryRetention { get }
    func saveVoiceHistoryRetention(_ retention: VoiceHistoryRetention)
    var appAppearance: AppAppearance { get }
    var usesGlassWindowBackground: Bool { get }
    var shouldShowMainWindowOnLaunch: Bool { get }
    var hasRequestedAccessibilityPermission: Bool { get }
    var automaticallyChecksForUpdates: Bool { get }
    var lastUpdateCheckDate: Date? { get }
    var cachedAvailableUpdate: AppRelease? { get }
    var globalShortcut: GlobalShortcutDescriptor { get }
    var agentResponseShortcut: GlobalShortcutDescriptor? { get }
    var recordingPlaybackBehavior: RecordingPlaybackBehavior { get }
    var soundCuesEnabled: Bool { get }
    var soundCueStyle: SoundCueStyle { get }
    var whisperConfiguration: WhisperConfiguration { get }
    var refinementConfiguration: RefinementConfiguration { get }
    var vocabularySettings: VocabularySettings { get }
    var hasVocabularySettings: Bool { get }
    func saveVocabularySettings(_ settings: VocabularySettings)
    func saveAppAppearance(_ appearance: AppAppearance)
    func saveUsesGlassWindowBackground(_ usesGlass: Bool)
    func markInitialWindowPresentationComplete()
    func markAccessibilityPermissionRequested()
    func saveAutomaticallyChecksForUpdates(_ isEnabled: Bool)
    func saveUpdateCheck(date: Date, availableUpdate: AppRelease?)
    func saveGlobalShortcut(_ shortcut: GlobalShortcutDescriptor)
    func saveAgentResponseShortcut(_ shortcut: GlobalShortcutDescriptor?)
    func saveRecordingPlaybackBehavior(_ behavior: RecordingPlaybackBehavior)
    func saveSoundCuesEnabled(_ isEnabled: Bool)
    func saveSoundCueStyle(_ style: SoundCueStyle)
    func saveWhisperConfiguration(_ configuration: WhisperConfiguration)
    func saveRefinementConfiguration(_ configuration: RefinementConfiguration)
}

final class UserDefaultsSettingsStore: SettingsStoreProtocol {
    private enum Keys {
        static let textTone = "dictation.textTone"
        static let historyRetention = "history.retentionDays"
        static let appAppearance = "app.appearance"
        static let usesGlassWindowBackground = "app.usesGlassWindowBackground"
        static let hasPresentedInitialWindow = "app.hasPresentedInitialWindow"
        static let hasRequestedAccessibilityPermission = "permissions.hasRequestedAccessibilityPermission"
        static let automaticallyChecksForUpdates = "updates.automaticallyChecks"
        static let lastUpdateCheckDate = "updates.lastCheckDate"
        static let cachedAvailableUpdate = "updates.cachedAvailableRelease"
        static let globalShortcut = "hotkey.globalShortcut"
        static let agentResponseShortcut = "hotkey.agentResponseShortcut"
        static let recordingPlaybackBehavior = "audio.recordingPlaybackBehavior"
        static let soundCuesEnabled = "audio.soundCuesEnabled"
        static let soundCueStyle = "audio.soundCueStyle"
        static let whisperConfiguration = "whisper.configuration"
        static let refinementConfiguration = "refinement.configuration"
        static let vocabularySettings = "vocabulary.settings"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var textTone: TextTone {
        defaults.string(forKey: Keys.textTone).flatMap(TextTone.init(rawValue:)) ?? .original
    }

    func saveTextTone(_ tone: TextTone) {
        defaults.set(tone.rawValue, forKey: Keys.textTone)
    }

    var historyRetention: HistoryRetention {
        guard defaults.object(forKey: Keys.historyRetention) != nil else { return .sevenDays }
        return HistoryRetention(rawValue: defaults.integer(forKey: Keys.historyRetention)) ?? .sevenDays
    }

    func saveHistoryRetention(_ retention: HistoryRetention) {
        defaults.set(retention.rawValue, forKey: Keys.historyRetention)
    }

    var voiceHistoryRetention: VoiceHistoryRetention {
        VoiceHistoryRetention.load(from: defaults)
    }

    func saveVoiceHistoryRetention(_ retention: VoiceHistoryRetention) {
        retention.save(to: defaults)
    }

    var appAppearance: AppAppearance {
        guard let rawValue = defaults.string(forKey: Keys.appAppearance) else {
            return .system
        }
        return AppAppearance(rawValue: rawValue) ?? .system
    }

    func saveAppAppearance(_ appearance: AppAppearance) {
        defaults.set(appearance.rawValue, forKey: Keys.appAppearance)
    }

    var usesGlassWindowBackground: Bool {
        defaults.object(forKey: Keys.usesGlassWindowBackground) as? Bool ?? true
    }

    func saveUsesGlassWindowBackground(_ usesGlass: Bool) {
        defaults.set(usesGlass, forKey: Keys.usesGlassWindowBackground)
    }

    var shouldShowMainWindowOnLaunch: Bool {
        !defaults.bool(forKey: Keys.hasPresentedInitialWindow)
    }

    var hasRequestedAccessibilityPermission: Bool {
        defaults.bool(forKey: Keys.hasRequestedAccessibilityPermission)
    }

    var automaticallyChecksForUpdates: Bool {
        if defaults.object(forKey: Keys.automaticallyChecksForUpdates) == nil {
            return Bundle.main.bundleIdentifier == "com.dictaflow"
        }

        return defaults.bool(forKey: Keys.automaticallyChecksForUpdates)
    }

    var lastUpdateCheckDate: Date? {
        defaults.object(forKey: Keys.lastUpdateCheckDate) as? Date
    }

    var cachedAvailableUpdate: AppRelease? {
        guard let data = defaults.data(forKey: Keys.cachedAvailableUpdate) else {
            return nil
        }

        return try? JSONDecoder().decode(AppRelease.self, from: data)
    }

    var globalShortcut: GlobalShortcutDescriptor {
        shortcut(forKey: Keys.globalShortcut) ?? .toggleDictation
    }

    var agentResponseShortcut: GlobalShortcutDescriptor? {
        shortcut(forKey: Keys.agentResponseShortcut)
    }

    private func shortcut(forKey key: String) -> GlobalShortcutDescriptor? {
        guard let data = defaults.data(forKey: key),
              let shortcut = try? JSONDecoder().decode(GlobalShortcutDescriptor.self, from: data),
              shortcut.isValid else { return nil }
        return shortcut
    }

    var whisperConfiguration: WhisperConfiguration {
        guard let data = defaults.data(forKey: Keys.whisperConfiguration) else {
            return .default
        }

        return (try? JSONDecoder().decode(WhisperConfiguration.self, from: data)) ?? .default
    }

    var recordingPlaybackBehavior: RecordingPlaybackBehavior {
        guard
            let rawValue = defaults.string(forKey: Keys.recordingPlaybackBehavior),
            let behavior = RecordingPlaybackBehavior(rawValue: rawValue)
        else {
            return .default
        }

        return behavior
    }

    var refinementConfiguration: RefinementConfiguration {
        guard let data = defaults.data(forKey: Keys.refinementConfiguration) else {
            return .default
        }

        return (try? JSONDecoder().decode(RefinementConfiguration.self, from: data)) ?? .default
    }

    var soundCuesEnabled: Bool {
        defaults.object(forKey: Keys.soundCuesEnabled) == nil
            ? true
            : defaults.bool(forKey: Keys.soundCuesEnabled)
    }

    var soundCueStyle: SoundCueStyle {
        defaults.string(forKey: Keys.soundCueStyle).flatMap(SoundCueStyle.init(rawValue:)) ?? .softDigital
    }

    func saveSoundCuesEnabled(_ isEnabled: Bool) {
        defaults.set(isEnabled, forKey: Keys.soundCuesEnabled)
    }

    func saveSoundCueStyle(_ style: SoundCueStyle) {
        defaults.set(style.rawValue, forKey: Keys.soundCueStyle)
    }

    func markInitialWindowPresentationComplete() {
        defaults.set(true, forKey: Keys.hasPresentedInitialWindow)
    }

    func markAccessibilityPermissionRequested() {
        defaults.set(true, forKey: Keys.hasRequestedAccessibilityPermission)
    }

    func saveAutomaticallyChecksForUpdates(_ isEnabled: Bool) {
        defaults.set(isEnabled, forKey: Keys.automaticallyChecksForUpdates)
    }

    func saveUpdateCheck(date: Date, availableUpdate: AppRelease?) {
        defaults.set(date, forKey: Keys.lastUpdateCheckDate)

        guard
            let availableUpdate,
            let data = try? JSONEncoder().encode(availableUpdate)
        else {
            defaults.removeObject(forKey: Keys.cachedAvailableUpdate)
            return
        }

        defaults.set(data, forKey: Keys.cachedAvailableUpdate)
    }

    func saveGlobalShortcut(_ shortcut: GlobalShortcutDescriptor) {
        guard let data = try? JSONEncoder().encode(shortcut) else {
            return
        }

        defaults.set(data, forKey: Keys.globalShortcut)
    }

    func saveAgentResponseShortcut(_ shortcut: GlobalShortcutDescriptor?) {
        guard let shortcut else {
            defaults.removeObject(forKey: Keys.agentResponseShortcut)
            return
        }
        guard let data = try? JSONEncoder().encode(shortcut) else { return }
        defaults.set(data, forKey: Keys.agentResponseShortcut)
    }

    func saveRecordingPlaybackBehavior(_ behavior: RecordingPlaybackBehavior) {
        defaults.set(behavior.rawValue, forKey: Keys.recordingPlaybackBehavior)
    }

    func saveWhisperConfiguration(_ configuration: WhisperConfiguration) {
        guard let data = try? JSONEncoder().encode(configuration) else {
            return
        }

        defaults.set(data, forKey: Keys.whisperConfiguration)
    }

    func saveRefinementConfiguration(_ configuration: RefinementConfiguration) {
        guard let data = try? JSONEncoder().encode(configuration) else {
            return
        }

        defaults.set(data, forKey: Keys.refinementConfiguration)
    }

    var hasVocabularySettings: Bool {
        defaults.data(forKey: Keys.vocabularySettings) != nil
    }

    var vocabularySettings: VocabularySettings {
        if let data = defaults.data(forKey: Keys.vocabularySettings) {
            // Malformed data is left untouched for recovery; callers see an
            // empty library until a successful save replaces it.
            return (try? JSONDecoder().decode(VocabularySettings.self, from: data)) ?? .empty
        }
        // Legacy migration: existing whisper terms become enabled hint-only entries.
        return .migrated(fromLegacyTerms: whisperConfiguration.customVocabulary)
    }

    func saveVocabularySettings(_ settings: VocabularySettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: Keys.vocabularySettings)
    }
}
