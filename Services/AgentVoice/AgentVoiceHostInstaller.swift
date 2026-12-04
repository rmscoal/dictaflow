import Darwin
import Foundation

/// Host setup for Agent Voice. Installs and verifies the bundled helper in
/// Codex and Muse Code, and updates owned user-level Claude Code registrations.
/// Codex and Claude also receive user-level lifecycle hook definitions, and
/// Claude and Muse receive a main-agent-only PreToolUse guard so child
/// agents cannot use Omdo voice tools. A configured entry means the
/// host can find the server, not that a live MCP connection exists: the
/// connection happens inside a new host session.
enum AgentVoiceHostInstaller {
    typealias Host = AgentVoiceHostAvailability.Host

    nonisolated static let serverAlias = "omdo"
    nonisolated static let legacyAlias = "dictaflow"
    nonisolated static let helperName = "omdo-mcp"
    nonisolated static let legacyHelperName = "dictaflow-mcp"

    static var bundledHelperURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/\(helperName)")
    }

    // MARK: - State

    struct HostState: Equatable, Sendable {
        var cliPath: String?
        var configuredEntryFound: Bool
        var entryMatchesCurrent: Bool
        /// Native hooks in the host's user-level hook file: lifecycle hooks
        /// for Codex and Claude, a main-agent-only tool guard for Claude and
        /// Muse. Always false for hosts without hook support.
        var hooksEntryFound: Bool = false
        var hooksMatchCurrent: Bool = false
        var entryDisabled: Bool = false
        /// The installed host CLI is below the version Agent Voice requires
        /// (Codex 0.156.0 for caller identity). The helper rejects every call
        /// from such a host, so no entry state may report it ready.
        var versionUnsupported: Bool = false
        var legacyEntryFound = false
        var updateInterrupted = false
        var canUpdateClaudeProfile = false

        var hooksConfigured: Bool { hooksEntryFound && hooksMatchCurrent }

        enum Status: Equatable, Sendable {
            case manualOnly
            case notFound
            case foundNotConfigured
            case configured
            case disabled
            case unsupportedVersion
            case migrationRequired
            case updateInterrupted
        }

        var status: Status {
            if updateInterrupted { return .updateInterrupted }
            if versionUnsupported { return .unsupportedVersion }
            if legacyEntryFound { return .migrationRequired }
            if entryDisabled { return .disabled }
            if configuredEntryFound, entryMatchesCurrent { return .configured }
            if cliPath != nil { return .foundNotConfigured }
            return .notFound
        }

        static func manualOnly(cliPath: String?) -> HostState {
            HostState(cliPath: cliPath, configuredEntryFound: false, entryMatchesCurrent: false)
        }
    }

    // MARK: - Command running

    struct CommandResult: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    protocol CommandRunner: Sendable {
        func run(executablePath: String, arguments: [String]) async throws -> CommandResult
    }

    nonisolated struct ProcessCommandRunner: CommandRunner {
        var overrides: [String: String] = [:]
        var workingDirectory: URL?

        func run(executablePath: String, arguments: [String]) async throws -> CommandResult {
            try Task.checkCancellation()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments
            // GUI launches may need the CLI's own directory to find node.
            var environment = ProcessInfo.processInfo.environment.merging(overrides) { _, override in override }
            process.currentDirectoryURL = workingDirectory
            let cliDirectory = URL(fileURLWithPath: executablePath).deletingLastPathComponent().path
            let inherited = environment["PATH"] ?? ""
            if !inherited.split(separator: ":").contains(Substring(cliDirectory)) {
                environment["PATH"] = inherited.isEmpty ? cliDirectory : "\(cliDirectory):\(inherited)"
            }
            process.environment = environment

            // Independent files let both streams drain as the CLI runs, and
            // descendants holding the descriptors open cannot delay completion.
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let out = directory.appendingPathComponent("stdout")
            let err = directory.appendingPathComponent("stderr")
            try Data().write(to: out)
            try Data().write(to: err)
            let stdout = try FileHandle(forUpdating: out)
            defer { try? stdout.close() }
            let stderr = try FileHandle(forUpdating: err)
            defer { try? stderr.close() }
            process.standardOutput = stdout
            process.standardError = stderr
            try Task.checkCancellation()
            try process.run()
            do {
                while process.isRunning { try await Task.sleep(for: .milliseconds(20)) }
                try Task.checkCancellation()
            } catch {
                if process.isRunning {
                    let pid = process.processIdentifier
                    let target = getpgid(pid) == pid ? -pid : pid
                    _ = kill(target, SIGTERM)
                    // The calling task is cancelled. Give the CLI a grace period,
                    // then observe its exit before returning to setup or rollback.
                    await Task.detached {
                        try? await Task.sleep(for: .milliseconds(200))
                        if target < 0 || process.isRunning { _ = kill(target, SIGKILL) }
                        let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
                        while process.isRunning, ContinuousClock.now < deadline {
                            try? await Task.sleep(for: .milliseconds(20))
                        }
                    }.value
                }
                throw error
            }
            try stdout.seek(toOffset: 0)
            try stderr.seek(toOffset: 0)
            let outputLimit = 2 * 1024 * 1024
            return CommandResult(exitCode: process.terminationStatus,
                                 stdout: String(decoding: try stdout.read(upToCount: outputLimit) ?? Data(), as: UTF8.self),
                                 stderr: String(decoding: try stderr.read(upToCount: outputLimit) ?? Data(), as: UTF8.self))
        }
    }

    // MARK: - Errors

    enum InstallerError: LocalizedError, Equatable {
        case helperMissing(String)
        case hostCLIMissing(String)
        case commandFailed(host: String, detail: String)
        case invalidSettings(path: String)
        case invalidHooksFile(path: String)
        case verificationFailed(host: String)
        case timedOut(host: String)

        var errorDescription: String? {
            switch self {
            case .helperMissing(let path):
                return "Omdo helper not found at \(path). Reinstall the app, then try again."
            case .hostCLIMissing(let host):
                return "\(host) was not found on this Mac, so automatic setup cannot run. Install the host CLI first, or use the manual setup below."
            case .commandFailed(let host, let detail):
                return "\(host) setup failed: \(detail) You can still use the manual setup below."
            case .invalidSettings(let path):
                return "The settings at \(path) could not be read safely. Review the JSON and try again."
            case .invalidHooksFile(let path):
                return "The hooks file at \(path) is not valid JSON, so Omdo hooks were not changed. Fix or move it aside, then try again."
            case .verificationFailed(let host):
                return "Omdo could not verify the \(host) configuration. Review the profile or use manual configuration."
            case .timedOut(let host):
                return "\(host) setup timed out. Try again, or use the manual setup below."
            }
        }
    }

    // MARK: - Arguments

    static func serverArguments(appID: String, installationID: UUID, host: Host) -> [String] {
        ["--app-id", appID, "--installation-id", installationID.uuidString, "--host", host.hostFlag]
    }

    static func museSettingsURL(homeDirectoryURL: URL? = nil, configHome: String? = nil) -> URL {
        let override = configHome ?? (homeDirectoryURL == nil ? ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"] : nil)
        let root = override.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
            ?? (homeDirectoryURL ?? defaultHomeDirectoryURL()).appendingPathComponent(".config", isDirectory: true)
        return root.appendingPathComponent("muse/settings.json")
    }

    /// Resolves the effective Codex home, honoring an explicit override or `CODEX_HOME`.
    private static func codexDirectoryURL(homeDirectoryURL: URL?, codexHome: String?) -> URL {
        // An explicit home is isolated from the running app's environment.
        let override = codexHome ?? (homeDirectoryURL == nil ? ProcessInfo.processInfo.environment["CODEX_HOME"] : nil)
        if let override, !override.isEmpty { return URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL }
        return (homeDirectoryURL ?? defaultHomeDirectoryURL()).appendingPathComponent(".codex", isDirectory: true)
    }

    /// User-level Codex hooks file documented at learn.chatgpt.com/docs/hooks.
    static func codexHooksURL(homeDirectoryURL: URL? = nil, codexHome: String? = nil) -> URL {
        codexDirectoryURL(homeDirectoryURL: homeDirectoryURL, codexHome: codexHome).appendingPathComponent("hooks.json")
    }

    /// User-level Codex configuration file. `codex mcp add` registers the
    /// server here, and Codex's own Always-allow persists per-tool approvals
    /// under the server's table in this same file.
    static func codexConfigURL(homeDirectoryURL: URL? = nil, codexHome: String? = nil) -> URL {
        codexDirectoryURL(homeDirectoryURL: homeDirectoryURL, codexHome: codexHome).appendingPathComponent("config.toml")
    }

    /// User-level Claude Code settings file documented at code.claude.com/docs/en/hooks.
    static func claudeSettingsURL(homeDirectoryURL: URL) -> URL {
        homeDirectoryURL.appendingPathComponent(".claude/settings.json")
    }

    static func defaultHomeDirectoryURL() -> URL {
        URL(fileURLWithPath: NSHomeDirectory())
    }

    // MARK: - Status and setup

    private static func migration(for host: Host, home: URL?) -> AgentVoiceHostMigration? {
        let base = home ?? defaultHomeDirectoryURL()
        switch host {
        case .codex:
            let directory = codexDirectoryURL(homeDirectoryURL: home, codexHome: nil).resolvingSymlinksInPath()
            return AgentVoiceHostMigration(host: host, configuration: directory.appendingPathComponent("config.toml"),
                                           hooks: directory.appendingPathComponent("hooks.json"),
                                           applicationSupport: base.appendingPathComponent("Library/Application Support"))
        case .museCode:
            let settings = museSettingsURL(homeDirectoryURL: home)
            let directory = settings.deletingLastPathComponent().resolvingSymlinksInPath()
            return AgentVoiceHostMigration(host: host, configuration: directory.appendingPathComponent(settings.lastPathComponent),
                                           hooks: nil, applicationSupport: base.appendingPathComponent("Library/Application Support"))
        case .claudeCode:
            let profile = claudeProfileDirectory(home)
            let usesOverride = home == nil && !(ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] ?? "").isEmpty
            let registry = usesOverride ? profile : base
            return AgentVoiceHostMigration(
                host: host, configuration: registry.resolvingSymlinksInPath().appendingPathComponent(".claude.json"),
                hooks: profile.resolvingSymlinksInPath().appendingPathComponent("settings.json"),
                applicationSupport: base.appendingPathComponent("Library/Application Support"))
        case .other: return nil
        }
    }

    static func refreshState(host: Host, executable: String, appID: String, installationID: UUID,
                             runner: any CommandRunner = ProcessCommandRunner(),
                             homeDirectoryURL: URL? = nil,
                             cliDiscovery: @Sendable (Host) -> String? = { AgentVoiceHostAvailability.check($0).foundCLI }) async -> HostState {
        let cliPath = cliDiscovery(host)
        var state = HostState(cliPath: cliPath, configuredEntryFound: false, entryMatchesCurrent: false)
        let arguments = serverArguments(appID: appID, installationID: installationID, host: host)
        let migration = migration(for: host, home: homeDirectoryURL)
        if migration?.hasPendingUpdate == true {
            state.updateInterrupted = true
            state.canUpdateClaudeProfile = host == .claudeCode && cliPath != nil
            return state
        }
        switch host {
        case .other:
            return .manualOnly(cliPath: cliPath)
        case .museCode:
            guard let url = migration?.configuration, let data = try? AgentVoiceHostMigration.read(url) else { return state }
            let entry = museEntryStatus(data: data, executable: executable, arguments: arguments)
            state.configuredEntryFound = entry.found
            state.entryMatchesCurrent = entry.matches
            state.entryDisabled = entry.disabled
            state.legacyEntryFound = museServerAliases(data).contains(legacyAlias)
            return withHookStatus(state, host: host, url: url, executable: executable)
        case .codex, .claudeCode:
            guard let cliPath else { return state }
            let probe = host == .codex
                ? migration.map { scopedRunner(runner, codexDirectory: $0.configuration.deletingLastPathComponent()) } ?? runner
                : runner
            guard let version = try? await run(probe, cli: cliPath, host: host, args: ["--version"]) else { return state }
            let supported = host == .codex ? supportsCodexIdentity(version.stdout) : supportsClaudeHooks(version.stdout)
            guard version.exitCode == 0, supported else { state.versionUnsupported = true; return state }
            if host == .claudeCode, let migration,
               let prepared = try? prepareClaudeUpdate(migration, executable: executable, arguments: arguments, ownsPath: {
                   AgentVoiceHostMigration.isOwnedHelper($0, current: executable, appID: appID)
               }) {
                state.canUpdateClaudeProfile = true
                state.legacyEntryFound = prepared.alias == legacyAlias
                if state.legacyEntryFound { return state }
            }
            let query = host == .codex ? ["mcp", "get", "--json"] : ["mcp", "get"]
            let legacy = try? await run(probe, cli: cliPath, host: host, args: query + [legacyAlias])
            state.legacyEntryFound = legacy?.exitCode == 0
            guard let current = try? await run(probe, cli: cliPath, host: host, args: query + [serverAlias]),
                  current.exitCode == 0 else { return state }
            state.configuredEntryFound = true
            if host == .codex {
                if let entry = try? JSONDecoder().decode(CodexEntry.self, from: Data(current.stdout.utf8)) {
                    state.entryMatchesCurrent = entry.matches(executable: executable, arguments: arguments)
                    state.entryDisabled = entry.enabled == false
                }
            } else {
                state.entryMatchesCurrent = claudeOutputMatches(output: current.stdout, executable: executable, arguments: arguments)
                state.entryDisabled = current.stdout.split(whereSeparator: \.isNewline).contains {
                    $0.trimmingCharacters(in: .whitespaces).hasPrefix("Status: ⊘ Disabled")
                }
            }
            let hooks = migration?.hooks ?? claudeProfileDirectory(homeDirectoryURL).appendingPathComponent("settings.json")
            return withHookStatus(state, host: host, url: hooks, executable: executable)
        }
    }

    static func setUp(host: Host, executable: String, appID: String, installationID: UUID,
                      agentVoiceEnabled: Bool, runner: any CommandRunner = ProcessCommandRunner(),
                      homeDirectoryURL: URL? = nil,
                      cliDiscovery: @Sendable (Host) -> String? = { AgentVoiceHostAvailability.check($0).foundCLI },
                      hostIdle: (@Sendable () async throws -> Bool)? = nil) async throws -> String {
        guard FileManager.default.isExecutableFile(atPath: executable) else { throw InstallerError.helperMissing(executable) }
        guard let migration = migration(for: host, home: homeDirectoryURL) else { throw AgentVoiceHostMigration.Failure.manual }
        let arguments = serverArguments(appID: appID, installationID: installationID, host: host)
        let config = migration.configuration
        let ownsPath: (String) -> Bool = {
            AgentVoiceHostMigration.isOwnedHelper($0, current: executable, appID: appID)
        }
        if host == .claudeCode {
            guard let cli = cliDiscovery(host) else { throw InstallerError.hostCLIMissing(host.name) }
            let version = try await run(runner, cli: cli, host: host, args: ["--version"])
            guard version.exitCode == 0, supportsClaudeHooks(version.stdout) else {
                throw InstallerError.commandFailed(host: host.name, detail: "Update Claude Code to 2.1.118 or later.")
            }
            try await updateClaudeProfile(migration, executable: executable, arguments: arguments,
                                          ownsPath: ownsPath, hostIdle: hostIdle)
            var message = "Omdo is configured in Claude Code. Start a new session to use it."
            if !agentVoiceEnabled { message += " Turn on Enable Agent Voice to use it." }
            return message
        }
        var disabled = false
        let cli: String?
        if host == .codex {
            guard let path = cliDiscovery(host) else { throw InstallerError.hostCLIMissing(host.name) }
            let version = try await run(runner, cli: path, host: host, args: ["--version"])
            guard version.exitCode == 0, supportsCodexIdentity(version.stdout) else {
                throw InstallerError.commandFailed(host: host.name, detail: "Update to stable Codex 0.156.0 or later.")
            }
            cli = path
        } else {
            cli = nil
        }
        // TOML forms the built-in editor cannot safely edit (inline tables,
        // multi-line values) fall back to the Codex CLI removing our entries
        // from a copy; the journaled transaction below still writes the result.
        var codexFallback: (original: Data, candidate: Data)?
        if host == .codex, let cli {
            let stored = (try? AgentVoiceHostMigration.read(config)) ?? nil
            if let original = stored {
                do {
                    _ = try CodexMCPConfiguration(original).candidate(executable: executable, arguments: arguments, ownsPath: ownsPath)
                } catch CodexMCPConfiguration.EditError.unsupported {
                    codexFallback = (original, try await cliCleanedCodexCandidate(
                        original: original, executable: executable, arguments: arguments, cli: cli, runner: runner,
                        ownsPath: ownsPath))
                } catch {}
            }
        }
        try await migration.apply(executable: executable, arguments: arguments) {
            let original = try AgentVoiceHostMigration.read(config)
            if let hooks = migration.hooks {
                let candidate: Data
                if let codexFallback, let original, codexFallback.original == original {
                    candidate = codexFallback.candidate
                } else {
                    let configuration = try CodexMCPConfiguration(original)
                    candidate = try configuration.candidate(executable: executable, arguments: arguments, ownsPath: ownsPath)
                }
                let originalHooks = try AgentVoiceHostMigration.read(hooks)
                let root = try configurationObject(originalHooks, path: hooks.path)
                let updated = try migratedHooks(root: root, host: host, executable: executable, ownsPath: ownsPath)
                return [try AgentVoiceHostMigration.change(at: config, original: original, candidate: candidate),
                        try AgentVoiceHostMigration.change(at: hooks, original: originalHooks, candidate: encodeJSON(updated))]
            }
            let candidate = try migratedMuseSettings(original, path: config.path, executable: executable,
                                                     arguments: arguments, ownsPath: ownsPath)
            return [try AgentVoiceHostMigration.change(at: config, original: original, candidate: candidate)]
        } verify: { changes, directory in
            if let cli {
                let isolated = directory.appendingPathComponent("verification-\(UUID().uuidString)")
                try MigrationFiles.makePrivateDirectory(isolated)
                defer { try? FileManager.default.removeItem(at: isolated) }
                let scoped = scopedRunner(runner, codexDirectory: isolated)
                try MigrationFiles.replaceDurably(changes[0].candidate, at: isolated.appendingPathComponent("config.toml"))
                let list = try await run(scoped, cli: cli, host: host, args: ["mcp", "list"])
                let entry = try await run(scoped, cli: cli, host: host, args: ["mcp", "get", "--json", serverAlias])
                let configuration = try CodexMCPConfiguration(changes[0].candidate)
                guard list.exitCode == 0, !configuration.aliases.contains(legacyAlias), entry.exitCode == 0,
                      let registration = try? JSONDecoder().decode(CodexEntry.self, from: Data(entry.stdout.utf8)),
                      registration.matches(executable: executable, arguments: arguments),
                      (registration.enabled == false) == configuration.isDisabled(alias: serverAlias),
                      hooksStatus(data: changes[1].candidate, host: host, executable: executable).matches else {
                    throw InstallerError.verificationFailed(host: host.name)
                }
                disabled = configuration.isDisabled(alias: serverAlias)
            } else {
                let data = changes[0].candidate
                let entry = museEntryStatus(data: data, executable: executable, arguments: arguments)
                guard entry.matches, !museServerAliases(data).contains(legacyAlias),
                      hooksStatus(data: data, host: host, executable: executable).matches else {
                    throw InstallerError.verificationFailed(host: host.name)
                }
                disabled = entry.disabled
            }
        } checkIdle: {
            let idle: Bool
            if let hostIdle { idle = try await hostIdle() }
            else { idle = try await isHostIdle(host) }
            guard idle else { throw AgentVoiceHostMigration.Failure.hostRunning(host.name) }
        }
        if disabled { return "Omdo is configured in \(host.name) and remains disabled in the host settings." }
        var message = "Omdo is configured in \(host.name). Start a new session to use it."
        if host == .codex { message += " In the new session, open /hooks and review and trust the Omdo hooks." }
        if !agentVoiceEnabled { message += " Turn on Enable Agent Voice to use it." }
        return message
    }

    /// Builds a candidate for a Codex config the TOML editor cannot parse, by
    /// letting the Codex CLI remove our server entries from an isolated copy.
    /// Each existing managed entry is decoded through the CLI and checked with
    /// `ownsPath` before any removal, so a helper path in a comment or an
    /// unrelated value is not ownership evidence. A profile with both aliases
    /// is a collision, and an entry whose ownership cannot be established
    /// keeps the manual path. The live file is only written later, inside the
    /// journaled migration.
    private static func cliCleanedCodexCandidate(original: Data, executable: String, arguments: [String],
                                                 cli: String, runner: any CommandRunner,
                                                 ownsPath: (String) -> Bool) async throws -> Data {
        guard String(data: original, encoding: .utf8) != nil else { throw CodexMCPConfiguration.EditError.unsupported }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("omdo-codex-fallback-\(UUID().uuidString)")
        try MigrationFiles.makePrivateDirectory(directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let isolatedConfig = directory.appendingPathComponent("config.toml")
        try MigrationFiles.replaceDurably(original, at: isolatedConfig)
        let scoped = scopedRunner(runner, codexDirectory: directory)
        // Decode every existing managed entry before removing anything.
        var existing: [String: CodexEntry] = [:]
        for alias in [legacyAlias, serverAlias] {
            guard let probe = try? await run(scoped, cli: cli, host: .codex, args: ["mcp", "get", "--json", alias]),
                  probe.exitCode == 0 else { continue }
            guard let entry = try? JSONDecoder().decode(CodexEntry.self, from: Data(probe.stdout.utf8)) else {
                throw CodexMCPConfiguration.EditError.unsupported
            }
            existing[alias] = entry
        }
        guard !existing.isEmpty else { throw CodexMCPConfiguration.EditError.unsupported }
        if existing.count > 1 { throw CodexMCPConfiguration.EditError.collision }
        for entry in existing.values where !ownsPath(entry.transport.command) {
            throw CodexMCPConfiguration.EditError.unknownOwner
        }
        guard existing.values.allSatisfy({ $0.enabledTools == nil && $0.disabledTools == nil }) else {
            throw CodexMCPConfiguration.EditError.unsupported
        }
        let disabled = existing.values.contains { $0.enabled == false }
        for alias in existing.keys {
            let removed = try await run(scoped, cli: cli, host: .codex, args: ["mcp", "remove", alias])
            guard removed.exitCode == 0 else {
                throw InstallerError.commandFailed(host: Host.codex.name,
                    detail: removed.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        let cleaned = try Data(contentsOf: isolatedConfig)
        let configuration = try CodexMCPConfiguration(cleaned)
        guard !configuration.aliases.contains(legacyAlias), !configuration.aliases.contains(serverAlias) else {
            throw InstallerError.verificationFailed(host: Host.codex.name)
        }
        return try configuration.candidate(
            executable: executable, arguments: arguments, newEntryDisabled: disabled, ownsPath: ownsPath)
    }

    static func claudeProfileDirectory(_ home: URL? = nil) -> URL {
        if home == nil, let override = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return claudeSettingsURL(homeDirectoryURL: home ?? defaultHomeDirectoryURL()).deletingLastPathComponent()
    }

    private static func scopedRunner(_ runner: any CommandRunner, codexDirectory: URL) -> any CommandRunner {
        guard var process = runner as? ProcessCommandRunner else { return runner }
        process.overrides["CODEX_HOME"] = codexDirectory.path
        process.workingDirectory = URL(fileURLWithPath: "/", isDirectory: true)
        return process
    }

    private static func run(_ runner: any CommandRunner, cli: String, host: Host, args: [String]) async throws -> CommandResult {
        try await withTimeout(seconds: 30, host: host.name) {
            try await runner.run(executablePath: cli, arguments: args)
        }
    }

    private static func isHostIdle(_ host: Host) async throws -> Bool {
        let process = ProcessCommandRunner()
        let match: [String]
        switch host {
        case .codex: match = ["-x", "codex|Codex|codex-app-server"]
        case .museCode: match = ["-x", "muse|Muse|muse-code|Muse Code"]
        case .claudeCode:
            match = ["-f", claudeProcessPattern]
        case .other: return false
        }
        let result = try await run(process, cli: "/usr/bin/pgrep", host: host, args: ["-u", String(getuid())] + match)
        if result.exitCode == 0 { return false }
        if result.exitCode == 1 { return true }
        throw AgentVoiceHostMigration.Failure.manual
    }

    // pgrep joins arguments with spaces. Allow spaces inside an absolute
    // directory path without crossing into a separate flag or absolute path.
    private static let claudeProcessDirectory =
        #"(/[^[:space:]]*([[:blank:]]+[^/[:space:]-][^[:space:]]*)*/|[^[:space:]]*/)"#

    // Anchor at the executable and, for Node, allow common options that take
    // a separate value before the Claude Code entry point.
    static let claudeProcessPattern =
        #"^\#(claudeProcessDirectory)?(claude|claude-code|claude/versions/[^[:space:]]+)([[:space:]]|$)|"#
        + #"^\#(claudeProcessDirectory)?node([[:space:]]+-[^[:space:]]+|[[:space:]]+(-r|--require|--import|--(experimental-)?loader|--env-file(-if-exists)?|(-C|--conditions))[[:space:]]+[^[:space:]]+)*"#
        + #"[[:space:]]+\#(claudeProcessDirectory)(@anthropic-ai/claude-code/cli\.js|\.bin/claude)([[:space:]]|$)"#

    // MARK: - Verification helpers

    private struct CodexEntry: Decodable {
        struct Transport: Decodable { var command: String; var args: [String]? }
        let transport: Transport
        let enabled: Bool?
        let enabledTools: [String]?
        let disabledTools: [String]?

        private enum CodingKeys: String, CodingKey {
            case transport, enabled
            case enabledTools = "enabled_tools"
            case disabledTools = "disabled_tools"
        }

        func matches(executable: String, arguments: [String]) -> Bool {
            transport.command == executable && transport.args == arguments
        }
    }

    static func codexEntryMatches(json: Data, executable: String, arguments: [String]) -> Bool {
        (try? JSONDecoder().decode(CodexEntry.self, from: json))?.matches(executable: executable, arguments: arguments) == true
    }

    /// Checks that `mcp get` output names the exact helper command and arguments.
    static func claudeOutputMatches(output: String, executable: String, arguments: [String]) -> Bool {
        let lines = Set(output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) })
        return lines.contains("Command: \(executable)") && lines.contains("Args: \(arguments.joined(separator: " "))")
    }

    /// The direct MCP caller identity pair first shipped in stable Codex 0.156.
    /// Reject unknown/prerelease formats rather than guessing their capabilities.
    static func supportsCodexIdentity(_ output: String) -> Bool {
        let words = output.split(whereSeparator: \.isWhitespace)
        guard words.count == 2, words[0] == "codex-cli" else { return false }
        let components = words[1].split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 3,
              components.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return false }
        let fields = components.compactMap { Int($0) }
        return fields.count == 3 && !fields.lexicographicallyPrecedes([0, 156, 0])
    }

    /// Reports whether a Claude Code version string supports hooks (2.1.118 or later).
    private static func supportsClaudeHooks(_ output: String) -> Bool {
        guard let version = output.split(whereSeparator: \.isWhitespace).first else { return false }
        let fields = version.split(separator: ".").compactMap { Int($0) }
        return fields.count == 3 && !fields.lexicographicallyPrecedes([2, 1, 118])
    }

    /// Reads the Omdo server entry, reporting whether it exists, matches, or is disabled.
    static func museEntryStatus(data: Data?, executable: String, arguments: [String]) -> (found: Bool, matches: Bool, disabled: Bool) {
        guard let data, !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = (json["mcp_servers"] ?? json["mcpServers"]) as? [String: Any],
              let entry = servers[serverAlias] as? [String: Any] else { return (false, false, false) }
        let matches = (entry["command"] as? String) == executable && (entry["args"] as? [String]) == arguments
            && (entry["transport"] ?? entry["type"]) as? String == "stdio"
        return (true, matches, (entry["enabled"] as? Bool) == false)
    }

    private static func configurationObject(_ data: Data?, path: String) throws -> [String: Any] {
        guard let data else { return [:] }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw InstallerError.invalidSettings(path: path)
        }
        return root
    }

    private static func encodeJSON(_ root: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    private static func claudeOwnedEntry(in root: [String: Any],
                                         ownsPath: (String) -> Bool) throws -> (String, [String: Any]) {
        let aliases = [legacyAlias, serverAlias]
        guard let servers = root["mcpServers"] as? [String: Any] else {
            throw AgentVoiceHostMigration.Failure.manual
        }
        let existing = aliases.filter { servers[$0] != nil }
        guard let alias = existing.first else { throw AgentVoiceHostMigration.Failure.manual }
        guard existing.count == 1, let entry = servers[alias] as? [String: Any],
              let command = entry["command"] as? String, ownsPath(command),
              entry["type"] == nil || (entry["type"] as? String) == "stdio" else {
            throw AgentVoiceHostMigration.Failure.conflict
        }
        if let projects = root["projects"] {
            guard let projects = projects as? [String: [String: Any]] else {
                throw AgentVoiceHostMigration.Failure.manual
            }
            for project in projects.values {
                guard let local = project["mcpServers"] else { continue }
                guard let local = local as? [String: Any], aliases.allSatisfy({ local[$0] == nil }) else {
                    throw AgentVoiceHostMigration.Failure.manual
                }
            }
        }
        return (alias, entry)
    }

    private static func updateClaudeProfile(_ migration: AgentVoiceHostMigration, executable: String,
                                            arguments: [String], ownsPath: (String) -> Bool,
                                            hostIdle: (@Sendable () async throws -> Bool)?) async throws {
        let config = migration.configuration
        try await migration.apply(executable: executable, arguments: arguments) {
            try prepareClaudeUpdate(migration, executable: executable, arguments: arguments, ownsPath: ownsPath).changes
        } verify: { changes, _ in
            if migration.hasPendingUpdate {
                let original = try configurationObject(changes[0].original, path: config.path)
                let (previousName, previousEntry) = try claudeOwnedEntry(in: original, ownsPath: ownsPath)
                let settings = try configurationObject(changes[1].original, path: changes[1].url.path)
                try checkClaudeServerPolicies(settings, previousName: previousName, previousEntry: previousEntry,
                                              command: [executable] + arguments)
            }
            let candidate = try configurationObject(changes[0].candidate, path: config.path)
            let (alias, entry) = try claudeOwnedEntry(in: candidate, ownsPath: { $0 == executable })
            guard alias == serverAlias, (entry["args"] as? [String]) == arguments,
                  hooksStatus(data: changes[1].candidate, host: .claudeCode, executable: executable).matches else {
                throw InstallerError.verificationFailed(host: Host.claudeCode.name)
            }
        } checkIdle: {
            let idle: Bool
            if let hostIdle { idle = try await hostIdle() }
            else { idle = try await isHostIdle(.claudeCode) }
            guard idle else { throw AgentVoiceHostMigration.Failure.hostRunning(Host.claudeCode.name) }
        }
    }

    private static func prepareClaudeUpdate(_ migration: AgentVoiceHostMigration, executable: String,
                                            arguments: [String], ownsPath: (String) -> Bool)
        throws -> (alias: String, changes: [AgentVoiceHostMigration.Change]) {
        guard let hooks = migration.hooks else { throw AgentVoiceHostMigration.Failure.manual }
        let config = migration.configuration
        let original = try AgentVoiceHostMigration.read(config)
        var root = try configurationObject(original, path: config.path)
        let (alias, existing) = try claudeOwnedEntry(in: root, ownsPath: ownsPath)
        var servers = root["mcpServers"] as? [String: Any] ?? [:]
        var entry = existing
        entry["command"] = executable
        entry["args"] = arguments
        servers.removeValue(forKey: alias)
        servers[serverAlias] = entry
        root["mcpServers"] = servers

        let originalHooks = try AgentVoiceHostMigration.read(hooks)
        let settings = try configurationObject(originalHooks, path: hooks.path)
        try checkClaudeServerPolicies(settings, previousName: alias, previousEntry: existing,
                                      command: [executable] + arguments)
        guard (settings["disableAllHooks"] as? Bool) != true else {
            throw AgentVoiceHostMigration.Failure.manual
        }
        var updated = try migratedHooks(root: settings, host: .claudeCode, executable: executable, ownsPath: ownsPath)
        if alias == legacyAlias {
            try renameClaudePolicies(registry: &root, settings: &updated)
        }
        let changes = [
            try AgentVoiceHostMigration.change(at: config, original: original, candidate: encodeJSON(root)),
            try AgentVoiceHostMigration.change(at: hooks, original: originalHooks, candidate: encodeJSON(updated))
        ]
        return (alias, changes)
    }

    private static func checkClaudeServerPolicies(_ settings: [String: Any], previousName: String,
                                                  previousEntry: [String: Any], command: [String]) throws {
        let previousArguments = previousEntry["args"] == nil ? [] : previousEntry["args"] as? [String]
        let previousCommand = previousArguments.flatMap { arguments in
            (previousEntry["command"] as? String).map { [$0] + arguments }
        }
        for key in ["allowedMcpServers", "deniedMcpServers"] {
            guard let value = settings[key] else { continue }
            guard let rules = value as? [[String: Any]] else { throw AgentVoiceHostMigration.Failure.manual }
            for rule in rules {
                if previousName != serverAlias, let name = rule["serverName"] as? String,
                   name == previousName || name == serverAlias {
                    throw AgentVoiceHostMigration.Failure.manual
                }
                guard let value = rule["serverCommand"] else { continue }
                guard let policyCommand = value as? [String], let previousCommand else {
                    throw AgentVoiceHostMigration.Failure.manual
                }
                guard previousCommand != command else { continue }
                // Claude can expand variables from a different environment.
                if policyCommand == previousCommand || policyCommand == command ||
                    [policyCommand, previousCommand, command].joined().contains(where: { $0.contains("${") }) {
                    throw AgentVoiceHostMigration.Failure.manual
                }
            }
        }
    }

    private static func renameClaudePolicies(registry: inout [String: Any], settings: inout [String: Any]) throws {
        if var projects = registry["projects"] as? [String: [String: Any]] {
            for (path, var project) in projects {
                guard let value = project["disabledMcpServers"] else { continue }
                guard let disabled = value as? [String] else { throw AgentVoiceHostMigration.Failure.manual }
                project["disabledMcpServers"] = disabled.map { $0 == legacyAlias ? serverAlias : $0 }
                projects[path] = project
            }
            registry["projects"] = projects
        }
        guard let value = settings["permissions"] else { return }
        guard var permissions = value as? [String: Any] else { throw AgentVoiceHostMigration.Failure.manual }
        let oldTool = "mcp__\(legacyAlias)"
        let newTool = "mcp__\(serverAlias)"
        for key in ["allow", "ask", "deny"] {
            guard let value = permissions[key] else { continue }
            guard let rules = value as? [String] else { throw AgentVoiceHostMigration.Failure.manual }
            permissions[key] = rules.map { rule in
                guard rule == oldTool || rule.hasPrefix(oldTool + "__") || rule.hasPrefix(oldTool + "(") else {
                    return rule
                }
                return newTool + rule.dropFirst(oldTool.count)
            }
        }
        settings["permissions"] = permissions
    }

    private static func museServerAliases(_ data: Data) -> Set<String> {
        guard let root = try? configurationObject(data, path: "") else { return [] }
        let regular = (root["mcp_servers"] as? [String: Any]) ?? [:]
        let alternate = (root["mcpServers"] as? [String: Any]) ?? [:]
        return Set(regular.keys).union(alternate.keys)
    }

    static func migratedMuseSettings(_ original: Data?, path: String, executable: String,
                                    arguments: [String], ownsPath: (String) -> Bool) throws -> Data {
        var root = try configurationObject(original, path: path)
        let key = root["mcpServers"] == nil ? "mcp_servers" : "mcpServers"
        guard !(root["mcp_servers"] != nil && root["mcpServers"] != nil),
              root[key] == nil || root[key] is [String: Any] else { throw InstallerError.invalidSettings(path: path) }
        var entries = (root[key] as? [String: Any]) ?? [:]
        guard entries[legacyAlias] == nil || entries[serverAlias] == nil else { throw AgentVoiceHostMigration.Failure.conflict }
        let existing = entries[legacyAlias] ?? entries[serverAlias]
        var entry: [String: Any]
        if let existing {
            // The helper path proves ownership; recorded arguments may name a
            // previous installation and are rewritten below.
            guard let owned = existing as? [String: Any],
                  let command = owned["command"] as? String, ownsPath(command),
                  (owned["transport"] ?? owned["type"]) as? String == "stdio" else {
                throw AgentVoiceHostMigration.Failure.conflict
            }
            entry = owned
            entry["command"] = executable
            entry["args"] = arguments
        } else {
            entry = ["transport": "stdio", "command": executable, "args": arguments, "mode": "optional"]
        }
        entries.removeValue(forKey: legacyAlias)
        entries[serverAlias] = entry
        root[key] = entries
        if root["schema_version"] == nil { root["schema_version"] = 1 }
        return try encodeJSON(migratedHooks(root: root, host: .museCode, executable: executable, ownsPath: ownsPath))
    }

    private static func migratedHooks(root: [String: Any], host: Host, executable: String,
                                      ownsPath: (String) -> Bool) throws -> [String: Any] {
        let aliases = [legacyAlias, serverAlias]
        // Claude accepts regex matchers such as "mcp__dictaflow.*".
        let matcherSuffix = host == .claudeCode ? #"(__|_?([^a-zA-Z0-9_-]|$))"# : "__"
        var updated = root
        if let existing = root["hooks"] {
            guard let hooks = existing as? [String: Any] else { throw AgentVoiceHostMigration.Failure.unownedHook }
            for (event, groupsValue) in hooks {
                guard let groups = groupsValue as? [[String: Any]] else { throw AgentVoiceHostMigration.Failure.unownedHook }
                for group in groups {
                    guard let handlers = group["hooks"] as? [[String: Any]] else { throw AgentVoiceHostMigration.Failure.unownedHook }
                    let matcher = group["matcher"] as? String
                    let reservedMatcher = aliases.contains {
                        matcher?.range(of: "mcp__\($0)\(matcherSuffix)", options: .regularExpression) != nil
                    }
                    for handler in handlers where isAgentVoiceHook(handler) || reservedMatcher {
                        var candidate = handler
                        if let status = candidate.removeValue(forKey: "statusMessage"),
                           !["Omdo: Agent Voice", "DictaFlow: Agent Voice"].contains(status as? String ?? "") {
                            throw AgentVoiceHostMigration.Failure.unownedHook
                        }
                        if let alias = candidate["server"] as? String, aliases.contains(alias), matcher == nil,
                           group.keys.allSatisfy({ $0 == "hooks" }),
                           var template = expectedHookHandler(for: host, event: event) {
                            template.removeValue(forKey: "statusMessage")
                            template["server"] = alias
                            if canonicalJSON(template) == canonicalJSON(candidate) { continue }
                            // Older DictaFlow releases shipped these Claude
                            // lifecycle hooks before forwarding child identity.
                            if host == .claudeCode, alias == legacyAlias,
                               var input = template["input"] as? [String: String] {
                                input.removeValue(forKey: "agent_id")
                                template["input"] = input
                                if canonicalJSON(template) == canonicalJSON(candidate) { continue }
                            }
                        }
                        if event == "PreToolUse", let matcher, aliases.contains(where: { matcher == "mcp__\($0)__.*" }),
                           group.keys.allSatisfy({ $0 == "hooks" || $0 == "matcher" }),
                           candidate["type"] as? String == "command", let command = candidate["command"] as? String {
                            let tokens = (candidate["args"] as? [String]).map { [command] + $0 } ?? shellTokens(command)
                            if let invoked = tokens.first, ownsPath(invoked),
                               Array(tokens.dropFirst()) == ["--hook-event", "PreToolUse", "--host", host.hostFlag],
                               Set(candidate.keys).isSubset(of: ["type", "command", "args", "timeout"]),
                               candidate["timeout"] == nil || candidate["timeout"] as? Int == 5 { continue }
                        }
                        throw AgentVoiceHostMigration.Failure.unownedHook
                    }
                }
            }
        }
        try applyHooksMerge(to: &updated, host: host, executable: executable, path: "host settings")
        return updated
    }

    // MARK: - Native lifecycle hooks

    /// Events with a documented Agent Voice hook, per host. Codex documents
    /// UserPromptSubmit, Stop, and Interrupt with a Codex-specific turn_id.
    /// Claude Code documents UserPromptSubmit and Stop with session_id only
    /// and has no Interrupt event, so none is invented for it. Both Claude
    /// and Muse document PreToolUse, which carries the main-agent-only
    /// voice guard. Muse documents command hooks only, so it receives the
    /// guard but no lifecycle hooks; its lifecycle stays model-driven
    /// through direct MCP calls, which the same guard filters.
    static func expectedHookEvents(for host: Host) -> [String] {
        switch host {
        case .codex: ["UserPromptSubmit", "Stop", "Interrupt"]
        case .claudeCode: ["UserPromptSubmit", "Stop", "PreToolUse"]
        case .museCode: ["PreToolUse"]
        case .other: []
        }
    }

    /// Matcher selecting every Omdo MCP tool for the PreToolUse guard.
    /// Both hosts document the `mcp__<server>__.*` form for this.
    static let omdoToolMatcher = "mcp__omdo__.*"

    /// The matcher Omdo installs for one event, or nil for events whose
    /// group carries no matcher. Lifecycle events match every occurrence.
    static func expectedHookMatcher(for host: Host, event: String) -> String? {
        switch (host, event) {
        case (.claudeCode, "PreToolUse"), (.museCode, "PreToolUse"): omdoToolMatcher
        default: nil
        }
    }

    /// The exact handler Omdo installs for one event. Identity of our
    /// own hooks is checked against the current and previously shipped shapes;
    /// setup replaces those with this exact definition and keeps every
    /// other handler untouched. The prompt text is captured only from the
    /// hook's explicit `prompt` payload field, never from a transcript.
    /// Claude inputs also substitute the host-supplied `${agent_id}` so the
    /// helper can reject hook-forwarded child turns; the field is absent in
    /// the main session.
    static func expectedHookHandler(for host: Host, event: String) -> [String: Any]? {
        let tool: String
        let input: [String: Any]
        switch (host, event) {
        case (.codex, "UserPromptSubmit"):
            tool = "on_user_prompt_submit"
            input = ["session_id": "${session_id}", "turn_id": "${turn_id}", "prompt": "${prompt}"]
        case (.codex, "Stop"):
            tool = "on_stop"
            input = ["session_id": "${session_id}", "turn_id": "${turn_id}"]
        case (.codex, "Interrupt"):
            tool = "on_interrupt"
            input = ["session_id": "${session_id}", "turn_id": "${turn_id}"]
        case (.claudeCode, "UserPromptSubmit"):
            tool = "on_user_prompt_submit"
            input = ["session_id": "${session_id}", "prompt": "${prompt}", "agent_id": "${agent_id}"]
        case (.claudeCode, "Stop"):
            tool = "on_stop"
            input = ["session_id": "${session_id}", "agent_id": "${agent_id}"]
        default: return nil
        }
        // `statusMessage` is the label Codex shows for the handler in /hooks
        // review (and while it runs) instead of "Unnamed hook". The JSON key is
        // camelCase per Codex's own handler schema. There is no `name` field:
        // unknown keys are tolerated but never displayed. Identification still
        // uses type + server only.
        return ["type": "mcp_tool", "server": serverAlias, "tool": tool, "input": input,
                "timeout": 2, "statusMessage": "Omdo: Agent Voice"]
    }

    /// The exact PreToolUse guard handler for one host. The helper runs once
    /// per Omdo tool call and denies child callers from host-supplied
    /// identity; it prints nothing for the main session. Both hosts use
    /// shell form with a quoted executable path: Claude Code added the
    /// exec-form `args` array only in 2.1.139, while setup still supports
    /// 2.1.118 and later, and Muse accepts shell form only. Identity of
    /// our own guard in a file is a `command` handler invoking
    /// `dictaflow-mcp --hook-event`; setup replaces those and keeps every
    /// other handler untouched.
    static func expectedCommandHookHandler(for host: Host, event: String, executable: String) -> [String: Any]? {
        switch (host, event) {
        case (.claudeCode, "PreToolUse"):
            return ["type": "command", "command": claudeGuardCommand(executable: executable),
                    "timeout": 5, "statusMessage": "Omdo: Agent Voice"]
        case (.museCode, "PreToolUse"):
            return ["type": "command", "command": museGuardCommand(executable: executable),
                    "timeout": 5, "statusMessage": "Omdo: Agent Voice"]
        default: return nil
        }
    }

    /// Shell command running the Claude Code PreToolUse guard. Single
    /// source for one-click setup and the manual snippet so the two cannot
    /// drift. Shell form runs on every supported Claude Code release
    /// (2.1.118 and later); the exec-form `args` array needs 2.1.139+.
    static func claudeGuardCommand(executable: String) -> String {
        "\(shellQuoted(executable)) --hook-event PreToolUse --host claude"
    }

    /// Shell command running the Muse PreToolUse guard. Single source for
    /// one-click setup and the manual snippet so the two cannot drift.
    static func museGuardCommand(executable: String) -> String {
        "\(shellQuoted(executable)) --hook-event PreToolUse --host muse"
    }

    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    /// The exact handler Omdo installs for one event, either kind.
    static func expectedAnyHookHandler(for host: Host, event: String, executable: String) -> [String: Any]? {
        expectedHookHandler(for: host, event: event)
            ?? expectedCommandHookHandler(for: host, event: event, executable: executable)
    }

    static func hooksStatus(data: Data?, host: Host, executable: String) -> (found: Bool, matches: Bool) {
        guard let data, !data.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hooks = root["hooks"] as? [String: Any] else { return (false, false) }
        var found = false
        var matches = !expectedHookEvents(for: host).isEmpty
            && (host != .claudeCode || (root["disableAllHooks"] as? Bool) != true)
        for event in expectedHookEvents(for: host) {
            let groups = (hooks[event] as? [[String: Any]]) ?? []
            let expectedMatcher = expectedHookMatcher(for: host, event: event)
            // Our handler counts only under the expected matcher. A copy
            // under another matcher (for example a hand-edited group) is
            // stale: it is found but never matches.
            let own = groups.filter { ($0["matcher"] as? String) == expectedMatcher }
                .flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }.filter(isAgentVoiceHook)
            let stray = groups.filter { ($0["matcher"] as? String) != expectedMatcher }
                .flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }.filter(isAgentVoiceHook)
            if !own.isEmpty || !stray.isEmpty { found = true }
            guard stray.isEmpty,
                  let expected = expectedAnyHookHandler(for: host, event: event, executable: executable),
                  own.count == 1, canonicalJSON(own[0]) == canonicalJSON(expected) else {
                matches = false
                continue
            }
        }
        // A stale Agent Voice handler under an event we no longer install
        // (for example Interrupt on Claude Code) also means not current.
        for (event, groups) in hooks where !expectedHookEvents(for: host).contains(event) {
            if hookHandlers(in: groups).contains(where: isAgentVoiceHook) { found = true; matches = false }
        }
        return (found, matches && found)
    }

    /// Merges Agent Voice hooks into a Codex `hooks.json` root object,
    /// preserving other top-level keys, events, groups, and handlers.
    static func mergedCodexHooks(existing: Data?) throws -> Data {
        // Codex installs no command hooks, so the executable is unused.
        try mergedHooksData(existing: existing, host: .codex,
                            path: codexHooksURL().path, executable: "")
    }

    /// Merges Agent Voice hooks into Claude Code `settings.json`, preserving
    /// every other setting and hook.
    static func mergedClaudeSettings(existing: Data?, executable: String) throws -> Data {
        try mergedHooksData(existing: existing, host: .claudeCode,
                            path: claudeSettingsURL(homeDirectoryURL: defaultHomeDirectoryURL()).path,
                            executable: executable)
    }

    private static func mergedHooksData(existing: Data?, host: Host, path: String, executable: String) throws -> Data {
        var root: [String: Any] = [:]
        if let existing {
            guard let parsed = try? JSONSerialization.jsonObject(with: existing) as? [String: Any] else {
                throw InstallerError.invalidHooksFile(path: path)
            }
            root = parsed
        }
        try applyHooksMerge(to: &root, host: host, executable: executable, path: path)
        return try JSONSerialization.data(withJSONObject: root,
                                          options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// Replaces our own handlers in a parsed hooks root with the exact
    /// current definitions, preserving every other key, event, group, and
    /// handler. Guard groups carry their matcher; lifecycle groups carry none.
    private static func applyHooksMerge(to root: inout [String: Any], host: Host, executable: String, path: String) throws {
        guard root["hooks"] == nil || root["hooks"] is [String: Any] else {
            throw InstallerError.invalidHooksFile(path: path)
        }
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        // Remove our own handlers everywhere first, so stale definitions
        // under events we no longer use cannot linger.
        for event in Array(hooks.keys) {
            guard let groups = hooks[event] as? [[String: Any]],
                  groups.allSatisfy({ $0["hooks"] is [[String: Any]] }) else {
                throw InstallerError.invalidHooksFile(path: path)
            }
            hooks[event] = groupsWithoutAgentVoice(in: groups)
        }
        for event in expectedHookEvents(for: host) {
            guard let handler = expectedAnyHookHandler(for: host, event: event, executable: executable) else { continue }
            var groups = hooks[event] as? [[String: Any]] ?? []
            if let matcher = expectedHookMatcher(for: host, event: event) {
                groups.append(["matcher": matcher, "hooks": [handler]])
            } else {
                groups.append(["hooks": [handler]])
            }
            hooks[event] = groups
        }
        root["hooks"] = hooks
    }

    private static func hookHandlers(in groupsValue: Any?) -> [[String: Any]] {
        guard let groups = groupsValue as? [[String: Any]] else { return [] }
        return groups.flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }
    }

    /// Strips Agent Voice handlers from hook groups, dropping groups left empty.
    private static func groupsWithoutAgentVoice(in groups: [[String: Any]]) -> [[String: Any]] {
        groups.compactMap { group in
            var copy = group
            let handlers = (group["hooks"] as? [[String: Any]]) ?? []
            let kept = handlers.filter { handler in !isAgentVoiceHook(handler) }
            if kept.count == handlers.count { return group }
            guard !kept.isEmpty else { return nil }
            copy["hooks"] = kept
            return copy
        }
    }

    private static func isAgentVoiceHook(_ handler: [String: Any]) -> Bool {
        if (handler["type"] as? String) == "mcp_tool", [serverAlias, legacyAlias].contains(handler["server"] as? String ?? "") { return true }
        // Our own PreToolUse guard, recognized by invocation shape, not by
        // substrings: the helper executable must be the invoked program and
        // `--hook-event` a separate argument. Shell form quotes the helper
        // path as the first token; a previous revision installed Claude's
        // guard in exec form (`command` naming the helper with `--hook-event`
        // in `args`), which still matches so setup replaces it. Stale paths
        // still match; a command that only mentions both strings (for
        // example a logger line) is not ours and is never stripped.
        guard (handler["type"] as? String) == "command",
              let command = handler["command"] as? String else { return false }
        if let args = handler["args"] as? [String] {
            return isHelperExecutable(command.trimmingCharacters(in: .whitespaces))
                && args.contains("--hook-event")
        }
        let tokens = shellTokens(command)
        guard let invoked = tokens.first, isHelperExecutable(invoked) else { return false }
        return tokens.dropFirst().contains("--hook-event")
    }

    private static func isHelperExecutable(_ token: String) -> Bool {
        [helperName, legacyHelperName].contains { token == $0 || token.hasSuffix("/" + $0) }
    }

    /// Splits a shell-form command into tokens, honoring single and double
    /// quotes (including the `'"'"'` escape `shellQuoted` produces), so a
    /// quoted helper path with spaces stays one token.
    private static func shellTokens(_ command: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var hasCurrent = false
        var quote: Character?
        for character in command {
            if let active = quote {
                if character == active { quote = nil } else { current.append(character) }
                hasCurrent = true
            } else if character == "'" || character == "\"" {
                quote = character
                hasCurrent = true
            } else if character.isWhitespace {
                if hasCurrent { tokens.append(current); current = ""; hasCurrent = false }
            } else {
                current.append(character)
                hasCurrent = true
            }
        }
        if hasCurrent { tokens.append(current) }
        return tokens
    }

    private static func canonicalJSON(_ value: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Attaches hook install status from a settings file to a host state.
    private static func withHookStatus(_ state: HostState, host: Host, url: URL, executable: String) -> HostState {
        var state = state
        let status = hooksStatus(data: try? Data(contentsOf: url), host: host, executable: executable)
        state.hooksEntryFound = status.found
        state.hooksMatchCurrent = status.matches
        return state
    }

    /// Runs an operation with a timeout, cancelling it and throwing when the deadline passes.
    static func withTimeout<T: Sendable>(seconds: UInt64, host: String,
                                                 operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw InstallerError.timedOut(host: host)
            }
            guard let result = try await group.next() else { throw InstallerError.timedOut(host: host) }
            group.cancelAll()
            return result
        }
    }

}
