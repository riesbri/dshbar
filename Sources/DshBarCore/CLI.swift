import CoreFoundation
import Darwin
import Foundation

public struct CLIRunResult: Equatable, Sendable {
    public let exitCode: Int32
    public let standardOutput: String
    public let standardError: String

    public init(exitCode: Int32, standardOutput: String = "", standardError: String = "") {
        self.exitCode = exitCode
        self.standardOutput = standardOutput
        self.standardError = standardError
    }
}

/// Read-only `dshbar` CLI core. Kept in DshBarCore so tests can inject environment and clock
/// without spawning processes; the executable target is a thin wrapper around `run`.
public enum DshBarCommand {
    public static let schemaVersion = 1
    public static let usage = """
    Usage: dshbar <command> [options]

      status [--json] [--remote HOST]...       Selected session state/outcome and metrics
      sessions [--json]                       All live sessions in picker order
      guard --fail-if approval|error|attention [--json] [--remote HOST]...
                                              Exit 3 when a session matches the condition
      diagnostics [--json]                    Source/reader diagnostics (home path shown as ~)
      history [--json] [--range today|7d|30d|90d|all]
                                              Exported aggregate turn history (default all)
      preferences export [--file PATH]        Write portable preferences JSON (stdout default)
      preferences import [--file PATH]        Apply portable preferences JSON (stdin default)

    Exit codes: 0 ok/clean, 1 usage error, 2 no sessions (status only),
                3 guard tripped, 4 one or more remote hosts failed.

    --remote HOST invokes `dshbar` on the remote host over non-interactive SSH
    (BatchMode, no forwarding) and keeps one section per host; hosts are never merged.

    Environment overrides (tests/isolated runs):
      DSHBAR_STATUS_DIR       v2 status directory (replaces the default v2 reader)
      DSHBAR_STATUS_V1_DIR    v1 status directory override
      DSHBAR_HISTORY_DIR      aggregate turn-history directory override
    """

    private enum GuardCondition: String, Codable, CaseIterable {
        case approval, error, attention
    }

    public static func run(arguments: [String],
                           environment: [String: String] = ProcessInfo.processInfo.environment,
                           appVersion: String = "unknown",
                           now: @escaping () -> UInt64 = Snapshot.monotonicMilliseconds,
                           standardInput: Data? = nil,
                           preferencesStore: PreferencesStore? = nil,
                           wallClock: @escaping () -> UInt64 = HistoryTime.wallClockMilliseconds,
                           calendar: Calendar = HistoryTime.currentCalendar,
                           remoteTimeoutMs: UInt64 = 5_000,
                           remoteOutputLimit: Int = 65_536,
                           hideProjectName: Bool = false,
                           herdrFocusProvider: (() -> HerdrFocusedPane?)? = nil) -> CLIRunResult {
        guard let command = arguments.first else { return usageError() }
        if command == "--help" || command == "-h" || command == "help" {
            guard arguments.count == 1 else { return usageError() }
            return CLIRunResult(exitCode: 0, standardOutput: usage + "\n")
        }
        switch command {
        case "status":
            let options: StatusOptions
            switch parseFlags(Array(arguments.dropFirst()), allowJSON: true, guardCondition: nil,
                              allowRemote: true) {
            case .failure(let message): return usageError(message)
            case .success(let parsed): options = StatusOptions(json: parsed.json, failIf: parsed.condition,
                                                               remotes: parsed.remotes)
            }
            guard options.failIf == nil else { return usageError("unexpected --fail-if for status") }
            return runStatus(environment: environment, hideProjectName: hideProjectName, json: options.json, now: now,
                             remotes: options.remotes, remoteTimeoutMs: remoteTimeoutMs,
                             remoteOutputLimit: remoteOutputLimit,
                             herdrFocusProvider: herdrFocusProvider)
        case "sessions":
            let parsed: ParsedFlags
            switch parseFlags(Array(arguments.dropFirst()), allowJSON: true, guardCondition: nil,
                              allowRemote: false) {
            case .failure(let message): return usageError(message)
            case .success(let value): parsed = value
            }
            guard parsed.condition == nil else { return usageError("unexpected --fail-if for sessions") }
            return runSessions(environment: environment, hideProjectName: hideProjectName, json: parsed.json, now: now,
                               herdrFocusProvider: herdrFocusProvider)
        case "guard":
            let parsed: ParsedFlags
            switch parseFlags(Array(arguments.dropFirst()), allowJSON: true, guardCondition: true,
                              allowRemote: true) {
            case .failure(let message): return usageError(message)
            case .success(let value): parsed = value
            }
            guard let raw = parsed.condition, let condition = GuardCondition(rawValue: raw) else {
                return usageError("guard requires --fail-if approval|error|attention")
            }
            return runGuard(environment: environment, hideProjectName: hideProjectName, condition: condition, json: parsed.json, now: now,
                            remotes: parsed.remotes, remoteTimeoutMs: remoteTimeoutMs,
                            remoteOutputLimit: remoteOutputLimit,
                            herdrFocusProvider: herdrFocusProvider)
        case "diagnostics":
            let parsed: ParsedFlags
            switch parseFlags(Array(arguments.dropFirst()), allowJSON: true, guardCondition: nil,
                              allowRemote: false) {
            case .failure(let message): return usageError(message)
            case .success(let value): parsed = value
            }
            guard parsed.condition == nil else { return usageError("unexpected --fail-if for diagnostics") }
            return runDiagnostics(environment: environment, appVersion: appVersion, json: parsed.json,
                                  now: now, wallClock: wallClock, calendar: calendar)
        case "history":
            let options: HistoryOptions
            switch parseHistoryOptions(Array(arguments.dropFirst())) {
            case .failure(let message): return usageError(message)
            case .success(let value): options = value
            }
            return runHistory(environment: environment, hideProjectName: hideProjectName, options: options,
                              wallClock: wallClock, calendar: calendar)
        case "preferences":
            let store = preferencesStore ?? PreferencesStore.resolved(environment: environment)
            return runPreferences(arguments: Array(arguments.dropFirst()),
                                  standardInput: standardInput, store: store)
        default:
            return usageError("unknown command: \(command)")
        }
    }

    // MARK: - Argument parsing

    private struct StatusOptions {
        let json: Bool
        let failIf: String?
        let remotes: [String]
    }

    private struct ParsedFlags {
        var json = false
        var condition: String?
        var remotes: [String] = []
    }

    private enum ParseResult {
        case success(ParsedFlags)
        case failure(String)
    }

    private static func parseFlags(_ arguments: [String], allowJSON: Bool, guardCondition: Bool?,
                                   allowRemote: Bool) -> ParseResult {
        var flags = ParsedFlags()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--remote" || argument.hasPrefix("--remote=") {
                guard allowRemote else { return .failure("unknown option: --remote") }
                let value: String
                if argument == "--remote" {
                    guard index + 1 < arguments.count else { return .failure("--remote requires a host") }
                    value = arguments[index + 1]
                    index += 2
                } else {
                    value = String(argument.dropFirst("--remote=".count))
                    index += 1
                }
                guard isValidRemoteHost(value) else { return .failure("invalid --remote host: \(value)") }
                flags.remotes.append(value)
            } else if argument == "--json" {
                guard allowJSON else { return .failure("unknown option: \(argument)") }
                guard !flags.json else { return .failure("duplicate option: --json") }
                flags.json = true
                index += 1
            } else if guardCondition == true, argument == "--fail-if" {
                guard flags.condition == nil else { return .failure("duplicate option: --fail-if") }
                guard index + 1 < arguments.count else { return .failure("--fail-if requires a value") }
                let value = arguments[index + 1]
                guard GuardCondition(rawValue: value) != nil else {
                    return .failure("invalid --fail-if value: \(value)")
                }
                flags.condition = value
                index += 2
            } else if guardCondition == true, argument.hasPrefix("--fail-if=") {
                guard flags.condition == nil else { return .failure("duplicate option: --fail-if") }
                let value = String(argument.dropFirst("--fail-if=".count))
                guard GuardCondition(rawValue: value) != nil else {
                    return .failure("invalid --fail-if value: \(value)")
                }
                flags.condition = value
                index += 1
            } else if argument.hasPrefix("-") {
                return .failure("unknown option: \(argument)")
            } else {
                return .failure("unexpected argument: \(argument)")
            }
        }
        return .success(flags)
    }

    // MARK: - Sources and selection

    private struct Scanned {
        let snapshots: [Snapshot]
        let reports: [SourceReport]
    }

    private static func makeSources(environment: [String: String]) -> [any StatusSource] {
        var sources: [any StatusSource] = []
        let v2Override = environment["DSHBAR_STATUS_DIR"] ?? environment["DSHBAR_STATUS_V2_DIR"]
        if let v2Override, !v2Override.isEmpty {
            sources.append(StatusDirectorySource(StatusDirectory(path: v2Override, format: .v2)))
        } else {
            sources.append(StatusDirectorySource(StatusDirectory.v2()))
        }
        if let v1Override = environment["DSHBAR_STATUS_V1_DIR"], !v1Override.isEmpty {
            sources.append(StatusDirectorySource(StatusDirectory(path: v1Override, format: .v1)))
        } else if v2Override == nil {
            sources.append(StatusDirectorySource(StatusDirectory()))
        }
        return sources
    }

    private static func scan(environment: [String: String], hideProjectName: Bool = false) -> Scanned {
        let sources = makeSources(environment: environment)
        var snapshots: [Snapshot] = []
        var reports: [SourceReport] = []
        for source in sources {
            let result = source.scan()
            snapshots.append(contentsOf: hideProjectName ? result.snapshots.map { $0.hidingProject() } : result.snapshots)
            reports.append(SourceReport(identifier: source.identifier, location: source.location,
                                        diagnostics: result.diagnostics))
        }
        snapshots.sort { $0.instanceID < $1.instanceID }
        return Scanned(snapshots: snapshots, reports: reports)
    }

    private static func automaticSelection(_ snapshots: [Snapshot], now: UInt64,
                                           focusedSessionID: String? = nil) -> Snapshot? {
        var selection = SessionSelection(startUptimeMs: now)
        return selection.update(snapshots, now: now, focusedSessionID: focusedSessionID)
    }

    private static func focusedSessionID(provider: (() -> HerdrFocusedPane?)?,
                                         snapshots: [Snapshot]) -> String? {
        guard let provider, !snapshots.isEmpty, let pane = provider() else { return nil }
        return HerdrFocusResolver.sessionID(foregroundPIDs: pane.foregroundPIDs, snapshots: snapshots)
    }

    // MARK: - Commands

    private static func runStatus(environment: [String: String], hideProjectName: Bool, json: Bool,
                                  now: @escaping () -> UInt64,
                                  remotes: [String] = [], remoteTimeoutMs: UInt64 = 5_000,
                                  remoteOutputLimit: Int = 65_536,
                                  herdrFocusProvider: (() -> HerdrFocusedPane?)? = nil) -> CLIRunResult {
        if !remotes.isEmpty {
            return runRemoteStatus(remotes: remotes, environment: environment, json: json,
                                   timeoutMs: remoteTimeoutMs, outputLimit: remoteOutputLimit)
        }
        let scanned = scan(environment: environment, hideProjectName: hideProjectName)
        let timestamp = now()
        let focusedID = focusedSessionID(provider: herdrFocusProvider, snapshots: scanned.snapshots)
        let selected = automaticSelection(scanned.snapshots, now: timestamp,
                                          focusedSessionID: focusedID)
        if json {
            let payload = StatusPayload(
                schemaVersion: schemaVersion,
                sessionCount: scanned.snapshots.count,
                session: selected.map { sessionPayload($0, selected: selected, now: timestamp) }
            )
            return CLIRunResult(exitCode: selected == nil ? 2 : 0,
                                standardOutput: encodeJSON(payload) + "\n")
        }
        guard let selected else {
            return CLIRunResult(exitCode: 2, standardOutput: "No active session\n")
        }
        let presentation = selected.presentation(now: timestamp)
        var lines = ["\(presentation.popoverLabel) — \(selected.menuLabel(now: timestamp))"]
        var identity: [String] = []
        if let project = presentation.profileTitle { identity.append(project) }
        if let detail = presentation.profileDetail { identity.append(detail) }
        if !identity.isEmpty { lines.append(identity.joined(separator: " · ")) }
        for metric in presentation.metrics {
            lines.append("\(metric.kind.label): \(metric.text)")
        }
        return CLIRunResult(exitCode: 0, standardOutput: lines.joined(separator: "\n") + "\n")
    }

    private static func runSessions(environment: [String: String], hideProjectName: Bool, json: Bool,
                                    now: @escaping () -> UInt64,
                                    herdrFocusProvider: (() -> HerdrFocusedPane?)? = nil) -> CLIRunResult {
        let scanned = scan(environment: environment, hideProjectName: hideProjectName)
        let timestamp = now()
        let focusedID = focusedSessionID(provider: herdrFocusProvider, snapshots: scanned.snapshots)
        let selected = automaticSelection(scanned.snapshots, now: timestamp,
                                          focusedSessionID: focusedID)
        let labels = Snapshot.sessionPickerLabels(for: scanned.snapshots)
        if json {
            let sessions = scanned.snapshots.map { snapshot in
                sessionPayload(snapshot, selected: selected, pickerLabel: labels[snapshot.id], now: timestamp)
            }
            let payload = SessionsPayload(schemaVersion: schemaVersion, count: sessions.count, sessions: sessions)
            return CLIRunResult(exitCode: 0, standardOutput: encodeJSON(payload) + "\n")
        }
        guard !scanned.snapshots.isEmpty else {
            return CLIRunResult(exitCode: 0, standardOutput: "No live sessions\n")
        }
        let lines = scanned.snapshots.map { snapshot -> String in
            let state = snapshot.completion?.kind.label ?? snapshot.state.label
            let showing = selected?.id == snapshot.id ? " · showing" : ""
            return "\(labels[snapshot.id] ?? "Session") — \(state)\(showing)"
        }
        return CLIRunResult(exitCode: 0, standardOutput: lines.joined(separator: "\n") + "\n")
    }

    private static func runGuard(environment: [String: String], hideProjectName: Bool, condition: GuardCondition, json: Bool,
                                 now: @escaping () -> UInt64,
                                 remotes: [String] = [], remoteTimeoutMs: UInt64 = 5_000,
                                 remoteOutputLimit: Int = 65_536,
                                 herdrFocusProvider: (() -> HerdrFocusedPane?)? = nil) -> CLIRunResult {
        if !remotes.isEmpty {
            return runRemoteGuard(condition: condition, remotes: remotes, environment: environment,
                                  json: json, timeoutMs: remoteTimeoutMs, outputLimit: remoteOutputLimit)
        }
        let scanned = scan(environment: environment, hideProjectName: hideProjectName)
        let timestamp = now()
        let matching = scanned.snapshots.filter { matches($0, condition: condition, now: timestamp) }
        let focusedID = focusedSessionID(provider: herdrFocusProvider, snapshots: scanned.snapshots)
        let matchingIDs = Set(matching.map(\.id))
        let matchingFocusedID = focusedID.flatMap { matchingIDs.contains($0) ? $0 : nil }
        let matched = matching.isEmpty ? nil : automaticSelection(matching, now: timestamp,
                                                                   focusedSessionID: matchingFocusedID)
        if json {
            let payload = GuardPayload(
                schemaVersion: schemaVersion,
                condition: condition.rawValue,
                tripped: matched != nil,
                sessionCount: scanned.snapshots.count,
                session: matched.map { sessionPayload($0, selected: matched, now: timestamp) }
            )
            return CLIRunResult(exitCode: matched == nil ? 0 : 3,
                                standardOutput: encodeJSON(payload) + "\n")
        }
        guard let matched else {
            return CLIRunResult(exitCode: 0, standardOutput: "clean (\(condition.rawValue))\n")
        }
        let state = matched.completion?.kind.label ?? matched.state.label
        let identity = matched.project ?? matched.model ?? matched.id
        return CLIRunResult(exitCode: 3,
                            standardOutput: "\(condition.rawValue): \(identity) — \(state)\n")
    }

    private static func matches(_ snapshot: Snapshot, condition: GuardCondition, now: UInt64) -> Bool {
        switch condition {
        case .approval:
            return snapshot.state.isApproval
        case .error:
            guard let completion = snapshot.completion else { return false }
            return completion.kind != .done
        case .attention:
            if snapshot.state.isApproval { return true }
            guard let completion = snapshot.completion else { return false }
            let ended = completion.endedUptimeMs
            guard now >= ended else { return true }
            return now - ended < SessionSelection.attentionWindowMs
        }
    }

    private static func runDiagnostics(environment: [String: String], appVersion: String, json: Bool,
                                       now: @escaping () -> UInt64,
                                       wallClock: @escaping () -> UInt64,
                                       calendar: Calendar) -> CLIRunResult {
        let scanned = scan(environment: environment)
        let timestamp = now()
        let conflict = environment["DSHLINE_STATUS_EXPORT"] == "1"
        let historyStore = HistoryStore(directory: HistoryStore.resolvedDirectory(environment: environment),
                                        wallClock: wallClock, calendar: calendar)
        let historyStats = try? historyStore.readOnlyDiagnostics()
        let summary = DiagnosticsSummary(appVersion: appVersion, sources: scanned.reports,
                                         liveSessionCount: scanned.snapshots.count,
                                         environmentExportConflict: conflict,
                                         historyRowCount: historyStats?.rows,
                                         historyFileBytes: historyStats?.bytes)
        if json {
            let homePath = environment["HOME"] ?? NSHomeDirectory()
            let sources = scanned.reports.map { report in
                DiagnosticsSourcePayload(
                    identifier: report.identifier,
                    location: report.location.map {
                        DiagnosticsSummary.abbreviatePath($0, homePath: homePath)
                    },
                    available: report.diagnostics.directoryAvailable,
                    scanned: report.diagnostics.scanned,
                    accepted: report.diagnostics.accepted,
                    rejectedTotal: report.diagnostics.rejected.values.reduce(0, +),
                    rejected: Dictionary(uniqueKeysWithValues: report.diagnostics.rejected.map {
                        ($0.key.rawValue, $0.value)
                    }),
                    scannedAtMs: report.diagnostics.scannedAtMs,
                    lastScan: summary.lastScanDescription(report, nowMs: timestamp)
                )
            }
            let payload = DiagnosticsPayload(
                schemaVersion: schemaVersion,
                appVersion: appVersion,
                liveSessions: scanned.snapshots.count,
                environmentExportConflict: conflict,
                sources: sources,
                history: historyStats.map { DiagnosticsHistoryPayload(rows: $0.rows, bytes: $0.bytes) }
            )
            return CLIRunResult(exitCode: 0, standardOutput: encodeJSON(payload) + "\n")
        }
        return CLIRunResult(exitCode: 0, standardOutput: summary.redactedText(nowMs: timestamp) + "\n")
    }

    // MARK: - History export

    private struct HistoryOptions {
        let json: Bool
        let range: HistoryRange
    }

    private static func parseHistoryOptions(_ arguments: [String]) -> PreferencesParseOutcome<HistoryOptions> {
        var json = false
        var range: HistoryRange?
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--json" {
                guard !json else { return .failure("duplicate option: --json") }
                json = true
                index += 1
            } else if argument == "--range" || argument.hasPrefix("--range=") {
                guard range == nil else { return .failure("duplicate option: --range") }
                let value: String
                if argument == "--range" {
                    guard index + 1 < arguments.count else { return .failure("--range requires a value") }
                    value = arguments[index + 1]
                    index += 2
                } else {
                    value = String(argument.dropFirst("--range=".count))
                    index += 1
                }
                guard !value.isEmpty else { return .failure("--range requires a value") }
                guard let parsed = HistoryRange(rawValue: value) else {
                    return .failure("invalid --range value: \(value)")
                }
                range = parsed
            } else if argument.hasPrefix("-") {
                return .failure("unknown option: \(argument)")
            } else {
                return .failure("unexpected argument: \(argument)")
            }
        }
        return .success(HistoryOptions(json: json, range: range ?? .all))
    }

    private static func runHistory(environment: [String: String], hideProjectName: Bool, options: HistoryOptions,
                                   wallClock: @escaping () -> UInt64,
                                   calendar: Calendar) -> CLIRunResult {
        let now = wallClock()
        let store = HistoryStore(directory: HistoryStore.resolvedDirectory(environment: environment),
                                 wallClock: wallClock, calendar: calendar)
        let records: [HistoryRecord]
        do {
            records = try store.readOnlyRecords(nowMs: now)
        } catch {
            return failure("history unavailable")
        }
        let filtered = HistoryRange.filter(records, range: options.range, nowMs: now, calendar: calendar)
        let trends = HistoryTrends.compute(from: filtered)
        if options.json {
            let turns = filtered.map { record in
                HistoryTurnPayload(
                    endedAtMs: record.endedAtMs, outcome: record.outcome.rawValue,
                    durationMs: record.durationMs, outputTokens: record.outputTokens,
                    speed: record.speed, model: record.model,
                    project: hideProjectName ? nil : record.project)
            }
            let payload = HistoryPayload(
                schemaVersion: schemaVersion, range: options.range.rawValue,
                count: turns.count, turns: turns,
                summary: HistorySummaryPayload(
                    turns: trends.turns, errors: trends.errors,
                    medianDurationMs: trends.medianDurationMs,
                    outputTokens: trends.outputTokens))
            return CLIRunResult(exitCode: 0, standardOutput: encodeJSON(payload) + "\n")
        }
        guard !filtered.isEmpty else {
            return CLIRunResult(exitCode: 0, standardOutput: "No recorded turns\n")
        }
        var lines = [trends.compactLine(label: "History (\(options.range.rawValue))")]
        for record in filtered {
            lines.append(historyTurnText(record, hideProjectName: hideProjectName))
        }
        return CLIRunResult(exitCode: 0, standardOutput: lines.joined(separator: "\n") + "\n")
    }

    private static func historyTurnText(_ record: HistoryRecord, hideProjectName: Bool) -> String {
        let formatter = ISO8601DateFormatter()
        var parts = [formatter.string(from: HistoryTime.date(record.endedAtMs)), record.outcome.rawValue]
        if let durationMs = record.durationMs { parts.append(DisplayText.duration(durationMs)) }
        if let outputTokens = record.outputTokens { parts.append("\(outputTokens) tokens") }
        if let speed = record.speed {
            parts.append(String(format: "%.1f tok/s", locale: Locale(identifier: "en_US_POSIX"), speed))
        }
        if let model = record.model { parts.append(model) }
        if !hideProjectName, let project = record.project { parts.append(project) }
        return parts.joined(separator: " · ")
    }

    // MARK: - Portable preferences

    private enum PreferencesAction: String {
        case export
        case importPrefs = "import"
    }

    private struct PreferencesFileOptions {
        let action: PreferencesAction
        let file: String?
    }

    private static let preferencesFileSizeLimit = 65_536

    /// Update-check state is machine-local: it must never be exported to or imported from
    /// a portable preferences document, so dotfiles import cannot opt a machine into
    /// network access.
    private static let nonPortablePreferenceKeys: Set<String> = [
        "checkForUpdates", "dismissedUpdateVersion", "claudeCodePromptDismissed",
    ]

    private enum PreferencesParseOutcome<T> {
        case success(T)
        case failure(String)
    }

    private static func parsePreferencesOptions(_ arguments: [String]) -> PreferencesParseOutcome<PreferencesFileOptions> {
        guard let actionToken = arguments.first, let action = PreferencesAction(rawValue: actionToken) else {
            return .failure("expected `preferences export` or `preferences import`")
        }
        var file: String?
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--file" || argument.hasPrefix("--file=") {
                guard file == nil else { return .failure("duplicate option: --file") }
                let value: String
                if argument == "--file" {
                    guard index + 1 < arguments.count else { return .failure("--file requires a path") }
                    value = arguments[index + 1]
                    index += 2
                } else {
                    value = String(argument.dropFirst("--file=".count))
                    index += 1
                }
                guard !value.isEmpty else { return .failure("--file requires a non-empty path") }
                file = value
            } else if argument.hasPrefix("-") {
                return .failure("unknown option: \(argument)")
            } else {
                return .failure("unexpected argument: \(argument)")
            }
        }
        return .success(PreferencesFileOptions(action: action, file: file))
    }

    private static func runPreferences(arguments: [String], standardInput: Data?,
                                       store: PreferencesStore) -> CLIRunResult {
        let options: PreferencesFileOptions
        switch parsePreferencesOptions(arguments) {
        case .failure(let message): return usageError(message)
        case .success(let value): options = value
        }
        switch options.action {
        case .export:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let preferencesData = try? encoder.encode(store.load()),
                  var preferencesObject = try? JSONSerialization.jsonObject(with: preferencesData) as? [String: Any] else {
                return failure("could not encode preferences")
            }
            for key in nonPortablePreferenceKeys {
                preferencesObject.removeValue(forKey: key)
            }
            let envelope: [String: Any] = [
                "version": Preferences.currentVersion,
                "preferences": preferencesObject,
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: envelope,
                                                          options: [.prettyPrinted, .sortedKeys]),
                  var text = String(data: data, encoding: .utf8) else {
                return failure("could not encode preferences")
            }
            text += "\n"
            if let path = options.file {
                do {
                    try Data(text.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
                } catch {
                    return failure("could not write \(path): \(error.localizedDescription)")
                }
                return CLIRunResult(exitCode: 0)
            }
            return CLIRunResult(exitCode: 0, standardOutput: text)
        case .importPrefs:
            let data: Data
            if let path = options.file {
                switch readPreferencesFile(path, limit: preferencesFileSizeLimit) {
                case .failure(let message): return failure(message)
                case .success(let fileData): data = fileData
                }
            } else if let standardInput {
                data = standardInput
            } else {
                do {
                    data = try readStandardInput(limit: preferencesFileSizeLimit)
                } catch {
                    return failure(error.localizedDescription)
                }
            }
            guard data.count <= preferencesFileSizeLimit else {
                return failure("preferences input exceeds \(preferencesFileSizeLimit) bytes")
            }
            switch decodePreferencesForImport(data) {
            case .failure(let message): return failure(message)
            case .success(var preferences):
                let local = store.load()
                preferences.checkForUpdates = local.checkForUpdates
                preferences.dismissedUpdateVersion = local.dismissedUpdateVersion
                preferences.claudeCodePromptDismissed = local.claudeCodePromptDismissed
                store.save(preferences)
                return CLIRunResult(exitCode: 0)
            }
        }
    }

    private static func decodePreferencesForImport(_ data: Data) -> PreferencesParseOutcome<Preferences> {
        guard !data.isEmpty else { return .failure("empty preferences input") }
        let raw: Any
        do {
            raw = try JSONSerialization.jsonObject(with: data)
        } catch {
            return .failure("malformed preferences JSON: \(error.localizedDescription)")
        }
        guard let object = raw as? [String: Any] else {
            return .failure("preferences must be a JSON object")
        }
        guard Set(object.keys) == Set(["version", "preferences"]) else {
            return .failure("preferences envelope must contain exactly `version` and `preferences`")
        }
        guard let rawVersion = object["version"] else {
            return .failure("preferences envelope is missing `version`")
        }
        guard let version = strictJSONInteger(rawVersion) else {
            return .failure("preferences envelope `version` must be a JSON integer")
        }
        guard version == Preferences.currentVersion else {
            return .failure("unsupported preferences envelope version")
        }
        guard let preferencesObject = object["preferences"] as? [String: Any] else {
            return .failure("`preferences` must be a JSON object")
        }
        guard let rawPreferencesVersion = preferencesObject["version"] else {
            return .failure("preferences payload is missing `version`")
        }
        guard let preferencesVersion = strictJSONInteger(rawPreferencesVersion) else {
            return .failure("preferences `version` must be a JSON integer")
        }
        guard preferencesVersion == Preferences.currentVersion else {
            return .failure("unsupported preferences version \(preferencesVersion)")
        }
        let machineLocalKeys = Set(preferencesObject.keys).intersection(nonPortablePreferenceKeys)
        guard machineLocalKeys.isEmpty else {
            return .failure("machine-local preference key(s) cannot be imported: \(machineLocalKeys.sorted().joined(separator: ", "))")
        }
        guard let defaultData = try? JSONEncoder().encode(Preferences.default),
              let defaultObject = try? JSONSerialization.jsonObject(with: defaultData) as? [String: Any] else {
            return .failure("could not derive preferences schema")
        }
        let allowedKeys = Set(defaultObject.keys).subtracting(nonPortablePreferenceKeys)
        let unknownKeys = Set(preferencesObject.keys).subtracting(allowedKeys)
        guard unknownKeys.isEmpty else {
            return .failure("unknown preferences key(s): \(unknownKeys.sorted().joined(separator: ", "))")
        }
        do {
            let preferenceData = try JSONSerialization.data(withJSONObject: preferencesObject)
            let preferences = try JSONDecoder().decode(Preferences.self, from: preferenceData)
            guard preferences.version == Preferences.currentVersion else {
                return .failure("unsupported preferences version \(preferences.version)")
            }
            return .success(preferences)
        } catch {
            return .failure("invalid preferences payload: \(error.localizedDescription)")
        }
    }

    /// JSONSerialization bridges booleans and numbers to NSNumber, and Swift's `as? Int`
    /// accepts `true` (1) and floating-point 1.0. Validate the underlying CF type so only
    /// actual JSON integers are accepted.
    private static func strictJSONInteger(_ value: Any) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFNumberGetTypeID(),
              !CFNumberIsFloatType(number) else {
            return nil
        }
        let int64 = number.int64Value
        return Int(exactly: int64)
    }

    /// Reads a regular file without following a final symlink, bounded to `limit` bytes.
    private static func readPreferencesFile(_ path: String, limit: Int) -> PreferencesParseOutcome<Data> {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            let code = errno
            if code == ELOOP {
                return .failure("refusing to read symlink: \(path)")
            }
            return .failure("could not read \(path): \(String(cString: strerror(code)))")
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            return .failure("could not read \(path): \(String(cString: strerror(errno)))")
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            return .failure("preferences file is not a regular file: \(path)")
        }
        guard info.st_size >= 0, info.st_size <= off_t(limit) else {
            return .failure("preferences file exceeds \(limit) bytes")
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Int(info.st_size))
        var chunk = [UInt8](repeating: 0, count: 8_192)
        while true {
            let count = chunk.withUnsafeMutableBytes { buffer in
                Darwin.read(fd, buffer.baseAddress, buffer.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                return .failure("could not read \(path): \(String(cString: strerror(errno)))")
            }
            guard bytes.count + count <= limit else {
                return .failure("preferences file exceeds \(limit) bytes")
            }
            bytes.append(contentsOf: chunk.prefix(count))
        }
        return .success(Data(bytes))
    }

    private static func readStandardInput(limit: Int) throws -> Data {
        var data = Data()
        let handle = FileHandle.standardInput
        while data.count <= limit {
            guard let chunk = try handle.read(upToCount: min(8_192, limit + 1 - data.count)),
                  !chunk.isEmpty else { break }
            data.append(chunk)
        }
        if data.count > limit {
            throw NSError(domain: "dshbar", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "preferences input exceeds \(limit) bytes",
            ])
        }
        return data
    }

    private static func failure(_ message: String) -> CLIRunResult {
        CLIRunResult(exitCode: 1, standardError: "dshbar: \(message)\n")
    }

    // MARK: - Remote hosts over SSH

    private struct SSHResult {
        let exitCode: Int32?
        let stdout: Data
        let stderr: Data
        let launchError: String?
        let timedOut: Bool
        let outputTooLarge: Bool
    }

    private struct RemoteStatusOutcome {
        let host: String
        let payload: StatusPayload?
        let rawSession: Any
        let error: String?
        var ok: Bool { error == nil }
    }

    private struct RemoteGuardOutcome {
        let host: String
        let payload: GuardPayload?
        let rawSession: Any
        let error: String?
        var ok: Bool { error == nil }
    }

    private static func isValidRemoteHost(_ host: String) -> Bool {
        guard !host.isEmpty, !host.hasPrefix("-") else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._@:[]%-")
        return host.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func shellQuote(_ value: String) -> String {
        if !value.isEmpty, value.unicodeScalars.allSatisfy({
            CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:=@%+").contains($0)
        }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static let remoteStderrLimit = 4_096
    // Bounded waits for termination and for draining output after the SSH child exits. A
    // normal exit closes the pipe write ends and is drained to EOF immediately; the caps only
    // stop us waiting forever on a grandchild that inherited the pipes.
    private static let remoteTerminateGraceNanos: UInt64 = 300_000_000
    private static let remoteKillGraceNanos: UInt64 = 300_000_000
    private static let remoteExitDrainGraceNanos: UInt64 = 500_000_000
    private static let remotePollIntervalMs: Int32 = 20

    private static func makeNonBlocking(_ descriptor: Int32) {
        let flags = fcntl(descriptor, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static func withCStringArray<T>(_ strings: [String],
                                            _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> T) -> T {
        var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        pointers.append(nil)
        defer {
            for pointer in pointers {
                if let pointer { free(pointer) }
            }
        }
        return pointers.withUnsafeBufferPointer { buffer in
            body(buffer.baseAddress!)
        }
    }

    private static func runSSH(host: String, remoteArguments: [String], environment: [String: String],
                               timeoutMs: UInt64, outputLimit: Int) -> SSHResult {
        // Spawn directly with posix_spawn and pipe(2) so the entire capture runs in this
        // thread with nonblocking fds and `poll`. There are no reader threads or handle
        // closures racing readers, and no Foundation Process monitor thread to depend on.
        let remoteCommand = (["dshbar"] + remoteArguments).map(shellQuote).joined(separator: " ")
        let sshArguments = [
            "/usr/bin/env",
            "ssh", "-T",
            "-o", "BatchMode=yes",
            "-o", "ClearAllForwardings=yes",
            "-o", "ForwardAgent=no",
            "-o", "ForwardX11=no",
            "-o", "PermitLocalCommand=no",
            "-o", "ConnectTimeout=5",
            "--", host, remoteCommand,
        ]
        let childEnvironment = environment.isEmpty ? ProcessInfo.processInfo.environment : environment
        let environmentStrings = childEnvironment.map { "\($0.key)=\($0.value)" }
        var outFds: [Int32] = [-1, -1]
        var errFds: [Int32] = [-1, -1]
        guard pipe(&outFds) == 0 else {
            return SSHResult(exitCode: nil, stdout: Data(), stderr: Data(),
                             launchError: "could not run ssh: \(String(cString: strerror(errno)))",
                             timedOut: false, outputTooLarge: false)
        }
        guard pipe(&errFds) == 0 else {
            let message = String(cString: strerror(errno))
            _ = Darwin.close(outFds[0])
            _ = Darwin.close(outFds[1])
            return SSHResult(exitCode: nil, stdout: Data(), stderr: Data(),
                             launchError: "could not run ssh: \(message)",
                             timedOut: false, outputTooLarge: false)
        }
        for descriptor in [outFds[0], outFds[1], errFds[0], errFds[1]] {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        }
        var actions: posix_spawn_file_actions_t? = nil
        let actionsInit = posix_spawn_file_actions_init(&actions)
        var actionsResult = actionsInit
        if actionsResult == 0 {
            actionsResult = posix_spawn_file_actions_addopen(
                &actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }
        if actionsResult == 0 {
            actionsResult = posix_spawn_file_actions_adddup2(
                &actions, outFds[1], STDOUT_FILENO)
        }
        if actionsResult == 0 {
            actionsResult = posix_spawn_file_actions_adddup2(
                &actions, errFds[1], STDERR_FILENO)
        }
        guard actionsResult == 0 else {
            if actionsInit == 0 { posix_spawn_file_actions_destroy(&actions) }
            for descriptor in [outFds[0], outFds[1], errFds[0], errFds[1]] {
                _ = Darwin.close(descriptor)
            }
            return SSHResult(exitCode: nil, stdout: Data(), stderr: Data(),
                             launchError: "could not run ssh: \(String(cString: strerror(actionsResult)))",
                             timedOut: false, outputTooLarge: false)
        }
        // Put the SSH child in its own process group (pgid == child pid) so timeout/oversize
        // termination can signal the whole tree, including ProxyCommand/helper grandchildren,
        // without ever signalling our own process group.
        var spawnAttributes: posix_spawnattr_t? = nil
        let attributesInit = posix_spawnattr_init(&spawnAttributes)
        var attributesResult = attributesInit
        if attributesResult == 0 {
            attributesResult = posix_spawnattr_setflags(
                &spawnAttributes, Int16(POSIX_SPAWN_SETPGROUP))
        }
        if attributesResult == 0 {
            attributesResult = posix_spawnattr_setpgroup(&spawnAttributes, 0)
        }
        guard attributesResult == 0 else {
            if attributesInit == 0 { posix_spawnattr_destroy(&spawnAttributes) }
            posix_spawn_file_actions_destroy(&actions)
            for descriptor in [outFds[0], outFds[1], errFds[0], errFds[1]] {
                _ = Darwin.close(descriptor)
            }
            return SSHResult(exitCode: nil, stdout: Data(), stderr: Data(),
                             launchError: "could not run ssh: \(String(cString: strerror(attributesResult)))",
                             timedOut: false, outputTooLarge: false)
        }
        var spawnedPID: pid_t = 0
        let spawnResult: Int32 = withCStringArray(sshArguments) { argv in
            withCStringArray(environmentStrings) { envp in
                var pid: pid_t = 0
                let result = posix_spawn(&pid, "/usr/bin/env", &actions, &spawnAttributes, argv, envp)
                if result == 0 { spawnedPID = pid }
                return result
            }
        }
        posix_spawn_file_actions_destroy(&actions)
        if attributesInit == 0 { posix_spawnattr_destroy(&spawnAttributes) }
        guard spawnResult == 0 else {
            for descriptor in [outFds[0], outFds[1], errFds[0], errFds[1]] {
                _ = Darwin.close(descriptor)
            }
            return SSHResult(exitCode: nil, stdout: Data(), stderr: Data(),
                             launchError: "could not run ssh: \(String(cString: strerror(spawnResult)))",
                             timedOut: false, outputTooLarge: false)
        }
        let pid = spawnedPID
        _ = Darwin.close(outFds[1])
        _ = Darwin.close(errFds[1])
        let outFD = outFds[0]
        let errFD = errFds[0]
        makeNonBlocking(outFD)
        makeNonBlocking(errFD)
        let start = DispatchTime.now().uptimeNanoseconds
        let timeoutNanos = timeoutMs.multipliedReportingOverflow(by: 1_000_000)
        let timeoutLimit = timeoutNanos.overflow ? UInt64.max : timeoutNanos.partialValue

        func elapsed(_ since: UInt64, _ now: UInt64) -> UInt64 {
            now >= since ? now - since : UInt64.max
        }

        var readBuffer = [UInt8](repeating: 0, count: 8_192)
        // Returns true at EOF or a hard read error. Reads at most 16 chunks per call so the
        // timeout/termination checks run even if a runaway writer keeps the pipe readable.
        func drain(_ descriptor: Int32, into data: inout Data, limit: Int,
                   exceeded: inout Bool) -> Bool {
            var chunks = 0
            while chunks < 16 {
                let count = readBuffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.read(descriptor, base, raw.count)
                }
                if count > 0 {
                    chunks += 1
                    let room = max(0, limit - data.count)
                    if count > room {
                        exceeded = true
                        if room > 0 { data.append(contentsOf: readBuffer[0..<room]) }
                    } else {
                        data.append(contentsOf: readBuffer[0..<count])
                    }
                    continue
                }
                if count == 0 { return true }
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return false }
                return true
            }
            return false
        }

        var stdout = Data()
        var stderr = Data()
        var stdoutExceeded = false
        // stderr past remoteStderrLimit is drained and discarded without failing the host.
        var stderrTruncated = false
        var stdoutOpen = true
        var stderrOpen = true
        var childExited = false
        var childStatus: Int32 = 0
        var childExitCode: Int32?
        var exitDetectedAt: UInt64?
        var timedOut = false
        var sigtermSentAt: UInt64?
        var sigkillSentAt: UInt64?

        func reapChild() {
            guard !childExited else { return }
            let result = waitpid(pid, &childStatus, WNOHANG)
            if result == pid {
                childExited = true
                if (childStatus & 0x7f) == 0 {
                    childExitCode = (childStatus >> 8) & 0xff
                } else if (childStatus & 0x7f) != 0x7f {
                    childExitCode = childStatus & 0x7f
                }
            } else if result < 0, errno == ECHILD {
                childExited = true
            }
        }

        while true {
            if stdoutOpen, drain(outFD, into: &stdout, limit: outputLimit, exceeded: &stdoutExceeded) {
                _ = Darwin.close(outFD)
                stdoutOpen = false
            }
            if stderrOpen, drain(errFD, into: &stderr, limit: remoteStderrLimit, exceeded: &stderrTruncated) {
                _ = Darwin.close(errFD)
                stderrOpen = false
            }
            reapChild()
            let now = DispatchTime.now().uptimeNanoseconds
            if childExited, exitDetectedAt == nil { exitDetectedAt = now }
            let terminationActive = timedOut || stdoutExceeded
            if childExited, !stdoutOpen, !stderrOpen {
                if !terminationActive || sigkillSentAt != nil { break }
            }

            if !childExited, !timedOut, elapsed(start, now) >= timeoutLimit {
                timedOut = true
            }
            if timedOut || stdoutExceeded {
                if sigtermSentAt == nil {
                    _ = kill(-pid, SIGTERM)
                    sigtermSentAt = now
                } else if sigkillSentAt == nil {
                    if elapsed(sigtermSentAt!, now) >= remoteTerminateGraceNanos {
                        _ = kill(-pid, SIGKILL)
                        sigkillSentAt = now
                    }
                } else if elapsed(sigkillSentAt!, now) >= remoteKillGraceNanos {
                    // Never wait indefinitely on a child/group that ignores even SIGKILL.
                    break
                }
            } else if let exitDetectedAt {
                if elapsed(exitDetectedAt, now) >= remoteExitDrainGraceNanos { break }
            }

            var descriptors: [pollfd] = []
            if stdoutOpen {
                descriptors.append(pollfd(fd: outFD, events: Int16(POLLIN), revents: 0))
            }
            if stderrOpen {
                descriptors.append(pollfd(fd: errFD, events: Int16(POLLIN), revents: 0))
            }
            descriptors.withUnsafeMutableBufferPointer { buffer in
                _ = poll(buffer.baseAddress, nfds_t(buffer.count), remotePollIntervalMs)
            }
        }
        reapChild()
        if stdoutOpen { _ = Darwin.close(outFD) }
        if stderrOpen { _ = Darwin.close(errFD) }
        let exitCode: Int32? = (childExited && !timedOut) ? childExitCode : nil
        return SSHResult(exitCode: exitCode, stdout: stdout, stderr: stderr,
                         launchError: nil, timedOut: timedOut,
                         outputTooLarge: stdoutExceeded)
    }

    private static func transportErrorMessage(_ result: SSHResult, timeoutMs: UInt64,
                                              outputLimit: Int) -> String? {
        if let launchError = result.launchError { return launchError }
        if result.timedOut { return "timed out after \(timeoutMs) ms" }
        if result.outputTooLarge { return "remote output exceeded \(outputLimit) bytes" }
        return nil
    }

    private static func sshExitMessage(_ result: SSHResult) -> String {
        let stderr = String(decoding: result.stderr, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = stderr.split(separator: "\n").first.map(String.init) ?? ""
        guard let exit = result.exitCode else { return "ssh terminated without an exit status" }
        switch exit {
        case 255:
            return firstLine.isEmpty ? "unreachable or SSH failure (exit 255)" : "unreachable or SSH failure: \(firstLine)"
        case 127, 126:
            return firstLine.isEmpty ? "remote dshbar CLI not found" : "remote dshbar CLI not found: \(firstLine)"
        default:
            return firstLine.isEmpty ? "ssh exit \(exit)" : "ssh exit \(exit): \(firstLine)"
        }
    }

    private static func runRemoteStatus(remotes: [String], environment: [String: String], json: Bool,
                                        timeoutMs: UInt64, outputLimit: Int) -> CLIRunResult {
        var outcomes: [RemoteStatusOutcome] = []
        for host in remotes {
            let ssh = runSSH(host: host, remoteArguments: ["status", "--json"], environment: environment,
                             timeoutMs: timeoutMs, outputLimit: outputLimit)
            if let error = transportErrorMessage(ssh, timeoutMs: timeoutMs, outputLimit: outputLimit) {
                outcomes.append(RemoteStatusOutcome(host: host, payload: nil, rawSession: NSNull(), error: error))
                continue
            }
            guard let exitCode = ssh.exitCode, exitCode == 0 || exitCode == 2 else {
                outcomes.append(RemoteStatusOutcome(host: host, payload: nil, rawSession: NSNull(),
                                                    error: sshExitMessage(ssh)))
                continue
            }
            do {
                let payload = try JSONDecoder().decode(StatusPayload.self, from: ssh.stdout)
                guard payload.schemaVersion == schemaVersion else {
                    outcomes.append(RemoteStatusOutcome(host: host, payload: nil, rawSession: NSNull(),
                                                        error: "unsupported remote schema version \(payload.schemaVersion)"))
                    continue
                }
                guard (exitCode == 0) == (payload.session != nil) else {
                    outcomes.append(RemoteStatusOutcome(host: host, payload: nil, rawSession: NSNull(),
                                                        error: "remote status/exit-code mismatch"))
                    continue
                }
                let object = try JSONSerialization.jsonObject(with: ssh.stdout) as? [String: Any]
                let rawSession: Any = object?["session"] ?? NSNull()
                outcomes.append(RemoteStatusOutcome(host: host, payload: payload, rawSession: rawSession, error: nil))
            } catch {
                outcomes.append(RemoteStatusOutcome(host: host, payload: nil, rawSession: NSNull(),
                                                    error: "invalid remote output: \(error.localizedDescription)"))
            }
        }
        let failed = outcomes.contains { !$0.ok }
        let hasSession = outcomes.contains { $0.payload?.session != nil }
        let exitCode: Int32 = failed ? 4 : (hasSession ? 0 : 2)
        if json {
            let hosts: [[String: Any]] = outcomes.map { outcome in
                if let error = outcome.error {
                    return ["host": outcome.host, "ok": false, "error": error]
                }
                return [
                    "host": outcome.host,
                    "ok": true,
                    "schema_version": schemaVersion,
                    "session_count": outcome.payload?.sessionCount ?? 0,
                    "session": outcome.rawSession,
                ]
            }
            let payload: [String: Any] = [
                "schema_version": schemaVersion,
                "remote": true,
                "hosts": hosts,
            ]
            return CLIRunResult(exitCode: exitCode, standardOutput: encodeJSONObject(payload) + "\n")
        }
        let sections = outcomes.map { outcome -> String in
            var lines = ["[\(outcome.host)]"]
            if let error = outcome.error {
                lines.append(terminalSafe("error: \(error)"))
            } else if let session = outcome.payload?.session {
                lines.append(contentsOf: statusTextLines(session).map(terminalSafe))
            } else {
                lines.append("No active session")
            }
            return lines.joined(separator: "\n")
        }
        return CLIRunResult(exitCode: exitCode, standardOutput: sections.joined(separator: "\n\n") + "\n")
    }

    private static func runRemoteGuard(condition: GuardCondition, remotes: [String],
                                       environment: [String: String], json: Bool,
                                       timeoutMs: UInt64, outputLimit: Int) -> CLIRunResult {
        var outcomes: [RemoteGuardOutcome] = []
        for host in remotes {
            let ssh = runSSH(host: host, remoteArguments: ["guard", "--fail-if", condition.rawValue, "--json"],
                             environment: environment, timeoutMs: timeoutMs, outputLimit: outputLimit)
            if let error = transportErrorMessage(ssh, timeoutMs: timeoutMs, outputLimit: outputLimit) {
                outcomes.append(RemoteGuardOutcome(host: host, payload: nil, rawSession: NSNull(), error: error))
                continue
            }
            guard let exitCode = ssh.exitCode, exitCode == 0 || exitCode == 3 else {
                outcomes.append(RemoteGuardOutcome(host: host, payload: nil, rawSession: NSNull(),
                                                   error: sshExitMessage(ssh)))
                continue
            }
            do {
                let payload = try JSONDecoder().decode(GuardPayload.self, from: ssh.stdout)
                guard payload.schemaVersion == schemaVersion else {
                    throw NSError(domain: "dshbar", code: 1, userInfo: [NSLocalizedDescriptionKey:
                        "unsupported remote schema version \(payload.schemaVersion)"])
                }
                guard payload.condition == condition.rawValue else {
                    throw NSError(domain: "dshbar", code: 1, userInfo: [NSLocalizedDescriptionKey:
                        "remote condition mismatch"])
                }
                guard payload.tripped == (exitCode == 3) else {
                    throw NSError(domain: "dshbar", code: 1, userInfo: [NSLocalizedDescriptionKey:
                        "remote guard/exit-code mismatch"])
                }
                let object = try JSONSerialization.jsonObject(with: ssh.stdout) as? [String: Any]
                let rawSession: Any = object?["session"] ?? NSNull()
                outcomes.append(RemoteGuardOutcome(host: host, payload: payload, rawSession: rawSession, error: nil))
            } catch {
                outcomes.append(RemoteGuardOutcome(host: host, payload: nil, rawSession: NSNull(),
                                                   error: "invalid remote output: \(error.localizedDescription)"))
            }
        }
        let tripped = outcomes.contains { $0.payload?.tripped == true }
        let failed = outcomes.contains { !$0.ok }
        let exitCode: Int32 = tripped ? 3 : (failed ? 4 : 0)
        if json {
            let hosts: [[String: Any]] = outcomes.map { outcome in
                if let error = outcome.error {
                    return ["host": outcome.host, "ok": false, "error": error]
                }
                return [
                    "host": outcome.host,
                    "ok": true,
                    "schema_version": schemaVersion,
                    "tripped": outcome.payload?.tripped ?? false,
                    "session_count": outcome.payload?.sessionCount ?? 0,
                    "session": outcome.rawSession,
                ]
            }
            let payload: [String: Any] = [
                "schema_version": schemaVersion,
                "condition": condition.rawValue,
                "remote": true,
                "tripped": tripped,
                "hosts": hosts,
            ]
            return CLIRunResult(exitCode: exitCode, standardOutput: encodeJSONObject(payload) + "\n")
        }
        let sections = outcomes.map { outcome -> String in
            var lines = ["[\(outcome.host)]"]
            if let error = outcome.error {
                lines.append(terminalSafe("error: \(error)"))
            } else if let payload = outcome.payload, payload.tripped, let session = payload.session {
                let stateLabel = session.presentation.outcomeLabel
                    ?? RunState(rawValue: session.presentation.state)?.label
                    ?? session.presentation.state
                let identity = session.presentation.project ?? session.presentation.model ?? session.snapshot.id
                lines.append(terminalSafe("\(condition.rawValue): \(identity) — \(stateLabel)"))
            } else {
                lines.append("clean (\(condition.rawValue))")
            }
            return lines.joined(separator: "\n")
        }
        return CLIRunResult(exitCode: exitCode, standardOutput: sections.joined(separator: "\n\n") + "\n")
    }

    /// Remote hosts are not trusted to write to the local terminal: drop control characters.
    private static func terminalSafe(_ text: String) -> String {
        DisplayText.compact(text, limit: 200) ?? ""
    }

    private static func statusTextLines(_ session: SessionPayload) -> [String] {
        let presentation = session.presentation
        var lines = ["\(presentation.label) — \(presentation.menuLabel)"]
        var identity: [String] = []
        if let title = presentation.profileTitle { identity.append(title) }
        if let detail = presentation.profileDetail { identity.append(detail) }
        if !identity.isEmpty { lines.append(identity.joined(separator: " · ")) }
        for metric in presentation.metrics {
            lines.append("\(metric.label): \(metric.text)")
        }
        return lines
    }

    private static func encodeJSONObject(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.prettyPrinted, .sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    // MARK: - JSON payloads

    private struct SessionPayload: Codable {
        let snapshot: Snapshot
        let presentation: PresentationPayload
        let pickerLabel: String?
        let selected: Bool

        enum CodingKeys: String, CodingKey {
            case snapshot, presentation, pickerLabel = "picker_label", selected
        }
    }

    private struct PresentationPayload: Codable {
        let label: String
        let state: String
        let outcome: String?
        let outcomeLabel: String?
        let project: String?
        let model: String?
        let reasoningEffort: String?
        let toolLabel: String?
        let menuLabel: String
        let profileTitle: String?
        let profileDetail: String?
        let metrics: [MetricPayload]

        enum CodingKeys: String, CodingKey {
            case label, state, outcome, project, model, metrics
            case outcomeLabel = "outcome_label"
            case reasoningEffort = "reasoning_effort"
            case toolLabel = "tool_label"
            case menuLabel = "menu_label"
            case profileTitle = "profile_title"
            case profileDetail = "profile_detail"
        }
    }

    private struct MetricPayload: Codable {
        let kind: String
        let label: String
        let value: String?
        let text: String
        let available: Bool
    }

    private struct StatusPayload: Codable {
        let schemaVersion: Int
        let sessionCount: Int
        let session: SessionPayload?

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case sessionCount = "session_count"
            case session
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(schemaVersion, forKey: .schemaVersion)
            try container.encode(sessionCount, forKey: .sessionCount)
            if let session { try container.encode(session, forKey: .session) }
            else { try container.encodeNil(forKey: .session) }
        }
    }

    private struct SessionsPayload: Codable {
        let schemaVersion: Int
        let count: Int
        let sessions: [SessionPayload]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version", count, sessions
        }
    }

    private struct GuardPayload: Codable {
        let schemaVersion: Int
        let condition: String
        let tripped: Bool
        let sessionCount: Int
        let session: SessionPayload?

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version", condition, tripped
            case sessionCount = "session_count"
            case session
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(schemaVersion, forKey: .schemaVersion)
            try container.encode(condition, forKey: .condition)
            try container.encode(tripped, forKey: .tripped)
            try container.encode(sessionCount, forKey: .sessionCount)
            if let session { try container.encode(session, forKey: .session) }
            else { try container.encodeNil(forKey: .session) }
        }
    }

    private struct HistoryTurnPayload: Codable {
        let endedAtMs: UInt64
        let outcome: String
        let durationMs: UInt64?
        let outputTokens: UInt64?
        let speed: Double?
        let model: String?
        let project: String?

        enum CodingKeys: String, CodingKey {
            case endedAtMs = "ended_at_ms"
            case outcome
            case durationMs = "duration_ms"
            case outputTokens = "output_tokens"
            case speed, model, project
        }
    }

    private struct HistorySummaryPayload: Codable {
        let turns: Int
        let errors: Int
        let medianDurationMs: UInt64?
        let outputTokens: UInt64?

        enum CodingKeys: String, CodingKey {
            case turns, errors
            case outputTokens = "output_tokens"
            case medianDurationMs = "median_duration_ms"
        }
    }

    private struct HistoryPayload: Codable {
        let schemaVersion: Int
        let range: String
        let count: Int
        let turns: [HistoryTurnPayload]
        let summary: HistorySummaryPayload

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case range, count, turns, summary
        }
    }

    private struct DiagnosticsHistoryPayload: Codable {
        let rows: Int
        let bytes: UInt64
    }

    private struct DiagnosticsSourcePayload: Codable {
        let identifier: String
        let location: String?
        let available: Bool
        let scanned: Int
        let accepted: Int
        let rejectedTotal: Int
        let rejected: [String: Int]
        let scannedAtMs: UInt64?
        let lastScan: String

        enum CodingKeys: String, CodingKey {
            case identifier, location, available, scanned, accepted, rejected
            case rejectedTotal = "rejected_total"
            case scannedAtMs = "scanned_at_ms"
            case lastScan = "last_scan"
        }
    }

    private struct DiagnosticsPayload: Codable {
        let schemaVersion: Int
        let appVersion: String
        let liveSessions: Int
        let environmentExportConflict: Bool
        let sources: [DiagnosticsSourcePayload]
        let history: DiagnosticsHistoryPayload?

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case appVersion = "app_version"
            case liveSessions = "live_sessions"
            case environmentExportConflict = "environment_export_conflict"
            case sources, history
        }
    }

    private static func sessionPayload(_ snapshot: Snapshot, selected: Snapshot?,
                                       pickerLabel: String? = nil, now: UInt64) -> SessionPayload {
        let presentation = snapshot.presentation(now: now)
        let metrics = presentation.metrics.map { metric in
            MetricPayload(kind: metricKindID(metric.kind), label: metric.kind.label,
                          value: metric.value, text: metric.text, available: metric.isAvailable)
        }
        return SessionPayload(
            snapshot: snapshot,
            presentation: PresentationPayload(
                label: presentation.popoverLabel,
                state: snapshot.state.rawValue,
                outcome: snapshot.turnOutcome,
                outcomeLabel: presentation.completionKind?.label,
                project: presentation.project,
                model: presentation.model,
                reasoningEffort: presentation.reasoningEffort,
                toolLabel: presentation.toolLabel,
                menuLabel: snapshot.menuLabel(now: now),
                profileTitle: presentation.profileTitle,
                profileDetail: presentation.profileDetail,
                metrics: metrics
            ),
            pickerLabel: pickerLabel,
            selected: selected?.id == snapshot.id
        )
    }

    private static func metricKindID(_ kind: MetricKind) -> String {
        switch kind {
        case .speed: return "speed"
        case .output: return "output"
        case .elapsed: return "elapsed"
        case .context: return "context"
        }
    }

    private static func encodeJSON<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value), let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    private static func usageError(_ message: String? = nil) -> CLIRunResult {
        var error = ""
        if let message { error += "dshbar: \(message)\n" }
        error += usage + "\n"
        return CLIRunResult(exitCode: 1, standardError: error)
    }
}
