import Darwin
import Foundation
import Testing
@testable import DshBarCore

@Suite
struct HistoryTests {
    private let manager = FileManager.default

    private func makeRoot() throws -> URL {
        let root = manager.temporaryDirectory.appendingPathComponent("dshbar-history-\(UUID().uuidString)")
        try manager.createDirectory(at: root, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        return root
    }

    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    private func fixedCalendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    private func dateMs(_ iso: String) throws -> UInt64 {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date: Date
        if let withFraction = formatter.date(from: iso) {
            date = withFraction
        } else {
            formatter.formatOptions = [.withInternetDateTime]
            date = try #require(formatter.date(from: iso), "invalid date: \(iso)")
        }
        return HistoryTime.milliseconds(date)
    }

    private func json(_ text: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    private func makeSnapshot(id: String = "41-11-1-0123456789abcdef", turn: UInt64 = 1,
                              outcome: String = "completed", ended: UInt64 = 1_000,
                              fields: [String: Any] = [:]) throws -> Snapshot {
        var object: [String: Any] = [
            "version": 2, "instance_id": id, "pid": 41,
            "process_start_sec": 11, "process_start_usec": 1,
            "revision": 1, "observed_uptime_ms": 2_000, "state": "ready",
            "turn": turn, "turn_outcome": outcome, "turn_ended_uptime_ms": ended,
        ]
        object.merge(fields) { $1 }
        return try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func mode(_ path: String) throws -> mode_t {
        var info = stat()
        try #require(stat(path, &info) == 0)
        return info.st_mode & 0o7777
    }

    private func text(_ path: String) throws -> String {
        String(decoding: try Data(contentsOf: URL(fileURLWithPath: path)), as: UTF8.self)
    }

    // MARK: - Store basics, permissions, privacy

    @Test func testHiddenProjectNameIsNeverStored() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HistoryStore(directory: root.appendingPathComponent("history").path)
        #expect(try store.ingest([makeSnapshot(fields: ["project": "SECRET_PROJECT"])], hideProjectName: true) == 1)
        let records = try store.readOnlyRecords()
        #expect(records.count == 1)
        #expect(records.first?.project == nil)
    }

    @Test func testStoreCreatesPrivateFilesAndStoresOnlyAggregates() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let now: UInt64 = 1_800_000_000_000
        let store = HistoryStore(directory: dir, wallClock: { now }, uptimeClock: { 50_000 },
                                 calendar: utcCalendar())
        let id = "41-11-1-0123456789abcdef"
        let snapshot = try makeSnapshot(id: id, turn: 7, outcome: "completed", ended: 49_000, fields: [
            "turn_elapsed_ms": 4_250,
            "output_tokens": 128,
            "tokens_per_second": 42.5,
            "throughput_kind": "completed_call",
            "project": "/Users/TOP_SECRET_CANARY/workspace/Project Alpha",
            "model": "Provider/Model Name",
            "tool_label": "TOOL_CANARY_Bash",
            "reasoning_effort": "EFFORT_CANARY",
            "context_percent": 23.0,
            "prompt": "PROMPT_CANARY_do_not_store",
        ])
        let added = try store.ingest([snapshot])
        #expect(added == 1)
        #expect(try mode(dir) == 0o700)
        let dataPath = "\(dir)/history.jsonl"
        let saltPath = "\(dir)/salt"
        #expect(try mode(dataPath) == 0o600)
        #expect(try mode(saltPath) == 0o600)
        #expect(try Data(contentsOf: URL(fileURLWithPath: saltPath)).count == 32)

        let records = try store.load()
        #expect(records.count == 1)
        let row = try #require(records.first)
        #expect(row.endedAtMs == now - 1_000)
        #expect(row.outcome == .completed)
        #expect(row.durationMs == 4_250)
        #expect(row.outputTokens == 128)
        #expect(row.speed == 42.5)
        #expect(row.model == "Provider/Model Name")
        #expect(row.project == "Project Alpha")

        let stored = try text(dataPath)
        #expect(stored.contains("\"key_hash\""))
        for canary in [id, "0123456789abcdef", "TOP_SECRET_CANARY", "/Users/", "TOOL_CANARY",
                       "EFFORT_CANARY", "PROMPT_CANARY", "context_percent"] {
            #expect(!stored.contains(canary), "stored history leaked \(canary)")
        }
        let saltData = try Data(contentsOf: URL(fileURLWithPath: saltPath))
        #expect(!String(decoding: saltData, as: UTF8.self).contains("0123456789abcdef"))

        // CLI export omits the internal key hash and every canary.
        let exported = DshBarCommand.run(arguments: ["history", "--json"],
                                         environment: ["DSHBAR_HISTORY_DIR": dir],
                                         wallClock: { now }, calendar: utcCalendar())
        #expect(exported.exitCode == 0)
        let object = try json(exported.standardOutput)
        let turns = try #require(object["turns"] as? [[String: Any]])
        #expect(turns.count == 1)
        #expect(turns[0]["key_hash"] == nil)
        let trimmedStored = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedRow = try #require(JSONSerialization.jsonObject(with: Data(trimmedStored.utf8)) as? [String: Any])
        let keyHash = try #require(storedRow["key_hash"] as? String)
        #expect(!exported.standardOutput.contains(keyHash))
        for canary in [id, "0123456789abcdef", "TOP_SECRET_CANARY", "/Users/", "TOOL_CANARY",
                       "EFFORT_CANARY", "PROMPT_CANARY"] {
            #expect(!exported.standardOutput.contains(canary), "export leaked \(canary)")
        }
        #expect(try store.readOnlyDiagnostics().rows == 1)
        #expect(try store.readOnlyDiagnostics().bytes == UInt64(Data(stored.utf8).count))
    }

    @Test func testPermissionsAndOwnershipAreEnforced() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let now: UInt64 = 1_800_000_000_000
        let store = HistoryStore(directory: dir, wallClock: { now }, uptimeClock: { 0 },
                                 calendar: utcCalendar())
        let snapshot = try makeSnapshot()
        #expect(try store.ingest([snapshot], nowMs: now, nowUptimeMs: 1_000) == 1)

        // Wrong directory mode is rejected.
        #expect(chmod(dir, 0o755) == 0)
        #expect(throws: HistoryStore.Failure.directory) { try store.readOnlyRecords() }
        #expect(chmod(dir, 0o700) == 0)
        #expect(try store.readOnlyRecords().count == 1)

        // Wrong data-file mode is rejected.
        let dataPath = "\(dir)/history.jsonl"
        #expect(chmod(dataPath, 0o644) == 0)
        #expect(throws: HistoryStore.Failure.file) { try store.readOnlyRecords() }
        #expect(chmod(dataPath, 0o600) == 0)

        // Wrong uid does not open the directory.
        let foreign = HistoryStore(directory: dir, uid: getuid() ^ 1, wallClock: { now },
                                   uptimeClock: { 0 }, calendar: utcCalendar())
        #expect(throws: HistoryStore.Failure.directory) { try foreign.load() }

        // A symlinked directory path is not followed.
        let link = root.appendingPathComponent("HistoryLink").path
        #expect(symlink(dir, link) == 0)
        let linked = HistoryStore(directory: link, wallClock: { now }, uptimeClock: { 0 },
                                  calendar: utcCalendar())
        #expect(throws: HistoryStore.Failure.directory) { try linked.load() }

        // The cutoff watermark file is verified (0600, owned) whenever read for load/ingest.
        #expect(try store.markIgnoreBeforeNow(nowMs: now) == now)
        let cutoffPath = "\(dir)/cutoff"
        #expect(try mode(cutoffPath) == 0o600)
        #expect(chmod(cutoffPath, 0o644) == 0)
        #expect(throws: HistoryStore.Failure.file) { try store.load() }
        #expect(chmod(cutoffPath, 0o600) == 0)
        #expect(try store.load().count == 1)
    }

    // MARK: - Idempotency and outcomes

    @Test func testIdempotentIngestAcrossReplayRevisionChurnAndRestart() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let now: UInt64 = 1_800_000_000_000
        let clock: () -> UInt64 = { now }
        let store = HistoryStore(directory: dir, wallClock: clock, uptimeClock: { 10_000 },
                                 calendar: utcCalendar())
        let snapshot = try makeSnapshot(turn: 1, outcome: "completed", ended: 9_000, fields: [
            "turn_elapsed_ms": 4_000, "output_tokens": 100,
            "tokens_per_second": 25.0, "throughput_kind": "completed_call",
            "project": "/tmp/demo", "model": "Demo Model",
        ])
        #expect(try store.ingest([snapshot], nowMs: now, nowUptimeMs: 10_000) == 1)
        let dataPath = "\(dir)/history.jsonl"
        let firstData = try Data(contentsOf: URL(fileURLWithPath: dataPath))

        // Repeated identical snapshots, revision churn, and a changed metric for the same
        // CompletionKey never add or rewrite a row.
        let churned = try makeSnapshot(turn: 1, outcome: "completed", ended: 9_000, fields: [
            "revision": 99, "observed_uptime_ms": 9_999,
            "turn_elapsed_ms": 9_999, "output_tokens": 999,
            "project": "/tmp/demo", "model": "Demo Model",
        ])
        #expect(try store.ingest([snapshot, snapshot, churned], nowMs: now + 5_000, nowUptimeMs: 15_000) == 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: dataPath)) == firstData)
        #expect(try store.load().count == 1)

        // A second turn on the same session is a new key.
        let second = try makeSnapshot(turn: 2, outcome: "error", ended: 9_500,
                                      fields: ["turn_elapsed_ms": 500])
        #expect(try store.ingest([second], nowMs: now + 1_000, nowUptimeMs: 10_500) == 1)
        #expect(try store.load().count == 2)

        // A fresh store instance over the same directory (app relaunch) sees both rows and
        // does not double-count a replay of either completion.
        let relaunched = HistoryStore(directory: dir, wallClock: clock, uptimeClock: { 20_000 },
                                      calendar: utcCalendar())
        #expect(try relaunched.load().count == 2)
        let beforeReplay = try Data(contentsOf: URL(fileURLWithPath: dataPath))
        #expect(try relaunched.ingest([snapshot, second], nowMs: now + 2_000, nowUptimeMs: 20_000) == 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: dataPath)) == beforeReplay)
        #expect(try relaunched.load().count == 2)
    }

    @Test func testOutcomeMappingAndNullableMetrics() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let now: UInt64 = 1_800_000_000_000
        let store = HistoryStore(directory: dir, wallClock: { now }, uptimeClock: { 1_000 },
                                 calendar: utcCalendar())
        let cases: [(String, HistoryOutcome)] = [
            ("completed", .completed), ("interrupted", .interrupted), ("error", .error),
            ("max-tokens", .maxTokens), ("blocked", .blocked), ("mystery", .unknown),
        ]
        var snapshots: [Snapshot] = []
        for (index, pair) in cases.enumerated() {
            let snapshot = try makeSnapshot(
                id: "50-11-1-00000000000000\(String(format: "%02x", index))",
                turn: UInt64(index + 1), outcome: pair.0, ended: 1_000, fields: [
                    "turn_elapsed_ms": 1_000 + UInt64(index),
                    "output_tokens": 10,
                    "tokens_per_second": 12.5,
                    "throughput_kind": "completed_call",
                ])
            snapshots.append(snapshot)
        }
        #expect(try store.ingest(snapshots, nowMs: now, nowUptimeMs: 1_000) == 6)
        let records = try store.load()
        #expect(records.map(\.outcome) == cases.map(\.1))
        for (index, record) in records.enumerated() {
            #expect(record.durationMs == 1_000 + UInt64(index))
            if record.outcome == .completed {
                #expect(record.outputTokens == 10)
                #expect(record.speed == 12.5)
            } else {
                // Speed and output belong only to a clean completion.
                #expect(record.outputTokens == nil)
                #expect(record.speed == nil)
            }
        }

        // Missing optional metrics stay nil rather than zero, and reported zero tokens is real.
        let minimal = try makeSnapshot(id: "51-11-1-0000000000000001", turn: 1,
                                       outcome: "completed", ended: 1_000)
        let zero = try makeSnapshot(id: "52-11-1-0000000000000001", turn: 1,
                                    outcome: "completed", ended: 1_000,
                                    fields: ["output_tokens": 0])
        #expect(try store.ingest([minimal], nowMs: now + 100, nowUptimeMs: 1_000) == 1)
        #expect(try store.ingest([zero], nowMs: now + 200, nowUptimeMs: 1_000) == 1)
        let all = try store.load()
        let minimalRow = try #require(all.first { $0.endedAtMs == now + 100 })
        #expect(minimalRow.outputTokens == nil)
        #expect(minimalRow.durationMs == nil)
        #expect(minimalRow.speed == nil)
        let zeroRow = try #require(all.first { $0.endedAtMs == now + 200 })
        #expect(zeroRow.outputTokens == 0)
    }

    // MARK: - Caps and corruption

    @Test func testAgeCapEvictsOlderThan90DaysOnLoad() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let base: UInt64 = 1_800_000_000_000
        let day: UInt64 = 86_400_000
        var wall = base
        let store = HistoryStore(directory: dir, wallClock: { wall }, uptimeClock: { 1_000 },
                                 calendar: utcCalendar())
        let oldest = try makeSnapshot(id: "60-11-1-0000000000000001", turn: 1, fields: [:])
        let middle = try makeSnapshot(id: "60-11-1-0000000000000002", turn: 2, fields: [:])
        let newest = try makeSnapshot(id: "60-11-1-0000000000000003", turn: 3, fields: [:])
        #expect(try store.ingest([oldest], nowMs: base, nowUptimeMs: 1_000) == 1)
        wall = base + 5 * day
        #expect(try store.ingest([middle], nowMs: wall, nowUptimeMs: 1_000) == 1)
        wall = base + 95 * day
        #expect(try store.ingest([newest], nowMs: wall, nowUptimeMs: 1_000) == 1)
        let records = try store.load(nowMs: wall)
        #expect(records.count == 2)
        let dataText = try text("\(dir)/history.jsonl")
        #expect(!dataText.contains("\"ended_at_ms\":\(base)"))
        #expect(dataText.contains("\"ended_at_ms\":\(base + 5 * day)"))
        #expect(dataText.contains("\"ended_at_ms\":\(base + 95 * day)"))
        #expect(try store.readOnlyDiagnostics().rows == 2)

        // Exactly at the 90-day boundary the row is retained (older than 90 days is evicted).
        let boundary = HistoryStore.sanitizeRows(
            [HistoryStore.StoredRow(v: 1, endedAtMs: base - 90 * day, outcome: .completed,
                                    durationMs: nil, outputTokens: nil, speed: nil, model: nil,
                                    project: nil, keyHash: String(repeating: "a", count: 64))],
            nowMs: base)
        #expect(boundary.rows.count == 1)
        let justOlder = HistoryStore.sanitizeRows(
            [HistoryStore.StoredRow(v: 1, endedAtMs: base - 90 * day - 1, outcome: .completed,
                                    durationMs: nil, outputTokens: nil, speed: nil, model: nil,
                                    project: nil, keyHash: String(repeating: "b", count: 64))],
            nowMs: base)
        #expect(justOlder.rows.isEmpty)
    }

    @Test func testCountCapEvictsOldestAndFileStaysBounded() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let base: UInt64 = 1_800_000_000_000
        let store = HistoryStore(directory: dir, wallClock: { base + 20_000 },
                                 uptimeClock: { 1_000 }, calendar: utcCalendar())

        // Pure cap helper: oldest rows go first by ended time, ties keep the later insertion.
        let synthetic = (0..<10_030).map { index in
            HistoryStore.StoredRow(v: 1, endedAtMs: base + UInt64(index), outcome: .completed,
                                   durationMs: nil, outputTokens: nil, speed: nil, model: nil,
                                   project: nil, keyHash: String(format: "%064x", index))
        }
        let capped = HistoryStore.sanitizeRows(synthetic, nowMs: base + 20_000)
        #expect(capped.rows.count == HistoryStore.maxTurns)
        #expect(capped.changed)
        #expect(capped.rows.first?.endedAtMs == base + 30)
        #expect(capped.rows.last?.endedAtMs == base + 10_029)

        // Synthetic churn through the real store: 10,050 settled turns, oldest 50 evicted.
        let wall = base + 10_049 * 1_000
        var snapshots: [Snapshot] = []
        var added = 0
        for batch in 0..<11 {
            snapshots.removeAll(keepingCapacity: true)
            for index in 0..<950 {
                let ordinal = batch * 950 + index
                if ordinal >= 10_050 { break }
                snapshots.append(try makeSnapshot(
                    id: "70-11-1-\(String(format: "%016x", ordinal))",
                    turn: UInt64(ordinal + 1), outcome: ordinal % 7 == 0 ? "error" : "completed",
                    ended: UInt64(ordinal) * 1_000, fields: [
                        "turn_elapsed_ms": UInt64(ordinal % 5_000),
                        "output_tokens": UInt64(ordinal % 300),
                        "tokens_per_second": 10.0, "throughput_kind": "completed_call",
                        "model": "Model Long Name", "project": "/tmp/project-\(ordinal % 50)",
                    ]))
            }
            // ended_at = wall - (uptime - ended_uptime) = base + ordinal * 1000.
            added += try store.ingest(snapshots, nowMs: wall, nowUptimeMs: wall - base)
        }
        #expect(added == 10_050)
        let records = try store.load(nowMs: wall)
        #expect(records.count == HistoryStore.maxTurns)
        #expect(records.first?.endedAtMs == base + 50_000)
        #expect(records.last?.endedAtMs == base + 10_049 * 1_000)
        let dataPath = "\(dir)/history.jsonl"
        let data = try Data(contentsOf: URL(fileURLWithPath: dataPath))
        #expect(data.count <= HistoryStore.maxFileBytes)
        let newlineCount = data.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        #expect(newlineCount == HistoryStore.maxTurns)
        let diagnostics = try store.readOnlyDiagnostics()
        #expect(diagnostics.rows == HistoryStore.maxTurns)
        #expect(diagnostics.bytes == UInt64(data.count))
    }

    @Test func testCorruptionTolerancePartialTrailingLineAndRecovery() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let now: UInt64 = 1_800_000_000_000
        let store = HistoryStore(directory: dir, wallClock: { now }, uptimeClock: { 1_000 },
                                 calendar: utcCalendar())
        #expect(try store.ingest([
            try makeSnapshot(id: "80-11-1-0000000000000001", turn: 1),
            try makeSnapshot(id: "80-11-1-0000000000000002", turn: 2),
        ], nowMs: now, nowUptimeMs: 1_000) == 2)

        // Simulate a crash mid-append: a partial trailing line with no newline.
        let dataPath = "\(dir)/history.jsonl"
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: dataPath))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"v\":1,\"ended_at_ms\":".utf8))
        try handle.close()

        let loaded = try store.load()
        #expect(loaded.count == 2)
        let compacted = try text(dataPath)
        #expect(compacted.hasSuffix("\n"))
        #expect(!compacted.contains("\"ended_at_ms\":\n"))
        #expect(compacted.split(separator: "\n").count == 2)
        #expect(try mode(dataPath) == 0o600)
        // No staging temp file is left behind.
        let names = try manager.contentsOfDirectory(atPath: dir).sorted()
        #expect(names == ["history.jsonl", "salt"])

        // Subsequent writes remain valid and parse after another reload.
        #expect(try store.ingest([try makeSnapshot(id: "80-11-1-0000000000000003", turn: 3)],
                                 nowMs: now, nowUptimeMs: 1_000) == 1)
        #expect(try store.load().count == 3)
        #expect(try store.readOnlyRecords().count == 3)

        // A valid final line missing its newline is accepted and normalized.
        let threeLines = try text(dataPath).split(separator: "\n").map(String.init)
        #expect(threeLines.count == 3)
        try Data(threeLines.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: dataPath))
        #expect(try mode(dataPath) == 0o600)
        let normalized = try store.load(nowMs: now)
        #expect(normalized.count == 3)
        #expect(try text(dataPath).hasSuffix("\n"))
        #expect(try store.readOnlyRecords().count == 3)
    }

    @Test func testInvalidMiddleLinesAndDuplicateKeysAreCompacted() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let now: UInt64 = 1_800_000_000_000
        let store = HistoryStore(directory: dir, wallClock: { now }, uptimeClock: { 1_000 },
                                 calendar: utcCalendar())
        #expect(try store.ingest([
            try makeSnapshot(id: "81-11-1-0000000000000001", turn: 1),
            try makeSnapshot(id: "81-11-1-0000000000000002", turn: 2),
        ], nowMs: now, nowUptimeMs: 1_000) == 2)
        let dataPath = "\(dir)/history.jsonl"
        let valid = try text(dataPath).split(separator: "\n").map(String.init)
        #expect(valid.count == 2)
        let corrupt = "\(valid[0])\nnot-json-at-all\n\(valid[1])\n\(valid[1])\n"
        try Data(corrupt.utf8).write(to: URL(fileURLWithPath: dataPath))
        #expect(try mode(dataPath) == 0o600)

        // Read-only view skips bad lines and deduplicates in memory without touching the file.
        let before = try Data(contentsOf: URL(fileURLWithPath: dataPath))
        #expect(try store.readOnlyRecords().count == 2)
        #expect(try Data(contentsOf: URL(fileURLWithPath: dataPath)) == before)

        // Mutating load compacts the file: one copy of each valid row, no invalid line.
        let loaded = try store.load(nowMs: now)
        #expect(loaded.count == 2)
        let compacted = try text(dataPath)
        #expect(compacted.split(separator: "\n").count == 2)
        #expect(!compacted.contains("not-json-at-all"))
        #expect(compacted.occurrences(of: "\"ended_at_ms\"") == 2)
    }

    // MARK: - Erase and concurrency

    @Test func testEraseRemovesRowsSaltAndFileAndAllowsReuse() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let now: UInt64 = 1_800_000_000_000
        let store = HistoryStore(directory: dir, wallClock: { now }, uptimeClock: { 1_000 },
                                 calendar: utcCalendar())
        let stillLive = try makeSnapshot()
        #expect(try store.ingest([stillLive], nowMs: now, nowUptimeMs: 1_000) == 1)
        #expect(try store.load().count == 1)

        // Orphan staging temp files from an interrupted atomic publication are cleaned by erase.
        let orphanNames = [
            ".history.jsonl.\(getpid()).tmp",
            ".salt.\(getpid()).tmp",
            ".cutoff.\(getpid()).tmp",
            ".history.jsonl.999999.tmp",
        ]
        for name in orphanNames {
            let path = "\(dir)/\(name)"
            try Data("stale".utf8).write(to: URL(fileURLWithPath: path))
            #expect(chmod(path, 0o600) == 0)
        }

        try store.erase()
        #expect(try store.load().isEmpty)
        #expect(!manager.fileExists(atPath: "\(dir)/history.jsonl"))
        #expect(!manager.fileExists(atPath: "\(dir)/salt"))
        for name in orphanNames {
            #expect(!manager.fileExists(atPath: "\(dir)/\(name)"), "\(name)")
        }
        #expect(try manager.contentsOfDirectory(atPath: dir).sorted() == ["cutoff"])
        #expect(try mode(dir) == 0o700)
        #expect(try mode("\(dir)/cutoff") == 0o600)
        #expect(try text("\(dir)/cutoff").trimmingCharacters(in: .whitespacesAndNewlines) == "\(now)")
        #expect(try store.readOnlyDiagnostics() == HistoryDiagnostics(rows: 0, bytes: 0))
        #expect(try store.trends(for: .today, nowMs: now).turns == 0)

        // The still-live Done snapshot ending at/before the watermark is skipped and does not
        // recreate the data or salt files under a fresh salt.
        #expect(try store.ingest([stillLive], nowMs: now, nowUptimeMs: 1_000) == 0)
        #expect(try store.load().isEmpty)
        #expect(try manager.contentsOfDirectory(atPath: dir).sorted() == ["cutoff"])

        // The read-only CLI sees an empty store with the cutoff present and changes nothing.
        let cli = DshBarCommand.run(arguments: ["history", "--json"],
                                    environment: ["DSHBAR_HISTORY_DIR": dir],
                                    wallClock: { now }, calendar: utcCalendar())
        #expect(cli.exitCode == 0)
        #expect(try json(cli.standardOutput)["count"] as? Int == 0)
        #expect(try manager.contentsOfDirectory(atPath: dir).sorted() == ["cutoff"])
        #expect(try mode("\(dir)/cutoff") == 0o600)

        // A completion settling after the erase is recorded with a fresh salt.
        let later = try makeSnapshot(id: "82-11-1-0000000000000001", turn: 9, ended: 5_000)
        #expect(try store.ingest([later], nowMs: now + 5_000, nowUptimeMs: 5_000) == 1)
        #expect(try store.load().count == 1)
        #expect(try mode("\(dir)/history.jsonl") == 0o600)
        #expect(try mode("\(dir)/salt") == 0o600)
        #expect(try mode("\(dir)/cutoff") == 0o600)

        // Erase on a store that has never written anything also persists the watermark.
        let absentDir = root.appendingPathComponent("NeverCreated").path
        let emptyStore = HistoryStore(directory: absentDir, wallClock: { now }, uptimeClock: { 0 },
                                      calendar: utcCalendar())
        try emptyStore.erase()
        #expect(manager.fileExists(atPath: absentDir))
        #expect(try mode(absentDir) == 0o700)
        #expect(try mode("\(absentDir)/cutoff") == 0o600)
        let oldSnapshot = try makeSnapshot(id: "82-11-1-0000000000000002", turn: 1, ended: 0)
        #expect(try emptyStore.ingest([oldSnapshot], nowMs: now, nowUptimeMs: 0) == 0)
        #expect(!manager.fileExists(atPath: "\(absentDir)/history.jsonl"))
        #expect(!manager.fileExists(atPath: "\(absentDir)/salt"))
    }

    @Test func testErasePublishesCutoffBeforeDeletingRowsAndAbortsIfCutoffCannotBePublished() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let now: UInt64 = 1_800_000_000_000
        let store = HistoryStore(directory: dir, wallClock: { now }, uptimeClock: { 1_000 },
                                 calendar: utcCalendar())
        let snapshot = try makeSnapshot()
        #expect(try store.ingest([snapshot]) == 1)
        let dataPath = "\(dir)/history.jsonl"
        let saltPath = "\(dir)/salt"
        #expect(manager.fileExists(atPath: dataPath))
        #expect(manager.fileExists(atPath: saltPath))

        // Make cutoff publication fail deterministically (a directory cannot be replaced by
        // the atomic rename). Erase must abort BEFORE removing rows or salt.
        let blocker = "\(dir)/cutoff"
        try manager.createDirectory(atPath: blocker, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocker)
        #expect(throws: HistoryStore.Failure.self) { try store.erase() }
        #expect(manager.fileExists(atPath: dataPath))
        #expect(manager.fileExists(atPath: saltPath))
        #expect(try manager.contentsOfDirectory(atPath: blocker).isEmpty)
        // Removing the blocker shows the original rows/salt survived the failed erase.
        try manager.removeItem(at: URL(fileURLWithPath: blocker))
        #expect(try store.load().count == 1)

        // A successful erase publishes the watermark; even if rows/salt were already absent
        // (simulated crash after cutoff publication), restart respects the watermark.
        try store.erase()
        #expect(!manager.fileExists(atPath: dataPath))
        #expect(!manager.fileExists(atPath: saltPath))
        #expect(try manager.contentsOfDirectory(atPath: dir).sorted() == ["cutoff"])
        let restarted = HistoryStore(directory: dir, wallClock: { now }, uptimeClock: { 1_000 },
                                     calendar: utcCalendar())
        #expect(try restarted.ingest([snapshot], nowMs: now, nowUptimeMs: 1_000) == 0)
        #expect(try restarted.load().isEmpty)
    }

    @Test func testEraseWatermarkPersistsAcrossRestartAndRepeatedEraseIsIdempotent() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let base: UInt64 = 1_800_000_000_000
        var wall = base
        var uptime: UInt64 = 10_000
        let calendar = utcCalendar()
        let store = HistoryStore(directory: dir, wallClock: { wall }, uptimeClock: { uptime },
                                 calendar: calendar)
        let first = try makeSnapshot(id: "d0-11-1-0000000000000001", turn: 1,
                                     outcome: "completed", ended: 9_000)
        let second = try makeSnapshot(id: "d0-11-1-0000000000000002", turn: 2,
                                      outcome: "completed", ended: 9_500,
                                      fields: ["turn_elapsed_ms": 500])
        #expect(try store.ingest([first, second]) == 2)
        try store.erase()
        #expect(try text("\(dir)/cutoff").trimmingCharacters(in: .whitespacesAndNewlines) == "\(base)")

        // A new store instance (app restart) honors the persisted watermark even though the
        // salt and rows are gone, with the still-live Done snapshots derived at or before it.
        uptime = 20_000
        let restarted = HistoryStore(directory: dir, wallClock: { wall }, uptimeClock: { uptime },
                                     calendar: calendar)
        #expect(try restarted.ingest([first, second]) == 0)
        #expect(try restarted.load().isEmpty)
        #expect(try manager.contentsOfDirectory(atPath: dir).sorted() == ["cutoff"])

        // A completion settling after the erase is still recorded.
        wall = base + 2_000
        uptime = 22_000
        let fresh = try makeSnapshot(id: "d0-11-1-0000000000000003", turn: 1,
                                     outcome: "completed", ended: 22_000)
        #expect(try restarted.ingest([fresh]) == 1)
        #expect(try restarted.load().count == 1)
        #expect(try mode("\(dir)/cutoff") == 0o600)
        #expect(try mode("\(dir)/history.jsonl") == 0o600)
        #expect(try mode("\(dir)/salt") == 0o600)

        // Repeated erase at the same wall clock is idempotent: no stale files accumulate and
        // the watermark advances to the erase time, blocking that completion too.
        try restarted.erase()
        try restarted.erase()
        #expect(try manager.contentsOfDirectory(atPath: dir).sorted() == ["cutoff"])
        #expect(try text("\(dir)/cutoff").trimmingCharacters(in: .whitespacesAndNewlines)
                == "\(base + 2_000)")
        #expect(try mode("\(dir)/cutoff") == 0o600)
        #expect(try restarted.ingest([fresh]) == 0)
        #expect(try manager.contentsOfDirectory(atPath: dir).sorted() == ["cutoff"])

        // A later erase advances the watermark; a clock rollback does not move it backward.
        wall = base + 3_000
        uptime = 23_000
        try restarted.erase()
        #expect(try text("\(dir)/cutoff").trimmingCharacters(in: .whitespacesAndNewlines)
                == "\(base + 3_000)")
        wall = base + 1_000
        try restarted.erase()
        #expect(try text("\(dir)/cutoff").trimmingCharacters(in: .whitespacesAndNewlines)
                == "\(base + 3_000)")

        // Another fresh instance still enforces the watermark from disk and records newer turns.
        let freshStore = HistoryStore(directory: dir, wallClock: { wall }, uptimeClock: { uptime },
                                      calendar: calendar)
        #expect(try freshStore.ingest([fresh]) == 0)
        wall = base + 4_000
        uptime = 24_000
        let newest = try makeSnapshot(id: "d0-11-1-0000000000000004", turn: 1,
                                      outcome: "completed", ended: 24_000)
        #expect(try freshStore.ingest([newest]) == 1)
        #expect(try freshStore.load().count == 1)
    }

    @Test func testMarkIgnoreBeforeNowBoundsReEnableWithoutBackfill() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let base: UInt64 = 1_800_000_000_000
        var wall = base
        var uptime: UInt64 = 10_000
        let calendar = utcCalendar()
        let store = HistoryStore(directory: dir, wallClock: { wall }, uptimeClock: { uptime },
                                 calendar: calendar)
        let beforeOptOut = try makeSnapshot(id: "e0-11-1-0000000000000001", turn: 1,
                                            outcome: "completed", ended: 9_000)
        #expect(try store.ingest([beforeOptOut]) == 1)
        let dataPath = "\(dir)/history.jsonl"
        let saltPath = "\(dir)/salt"
        let dataBefore = try Data(contentsOf: URL(fileURLWithPath: dataPath))
        let saltBefore = try Data(contentsOf: URL(fileURLWithPath: saltPath))

        // Disabling history marks the opt-out boundary without deleting prior rows or salt.
        wall = base + 1_000
        uptime = 11_000
        #expect(try store.markIgnoreBeforeNow() == base + 1_000)
        #expect(try Data(contentsOf: URL(fileURLWithPath: dataPath)) == dataBefore)
        #expect(try Data(contentsOf: URL(fileURLWithPath: saltPath)) == saltBefore)

        // During opt-out a completion settles but is not recorded.
        let duringOptOut = try makeSnapshot(id: "e0-11-1-0000000000000002", turn: 1,
                                            outcome: "completed", ended: 14_000)

        // Re-enabling at a later boundary preserves existing rows/salt and does not backfill
        // either the earlier live snapshot or the opt-out completion.
        wall = base + 10_000
        uptime = 20_000
        #expect(try store.markIgnoreBeforeNow() == base + 10_000)
        #expect(try text("\(dir)/cutoff").trimmingCharacters(in: .whitespacesAndNewlines)
                == "\(base + 10_000)")
        #expect(try mode("\(dir)/cutoff") == 0o600)
        #expect(try Data(contentsOf: URL(fileURLWithPath: dataPath)) == dataBefore)
        #expect(try Data(contentsOf: URL(fileURLWithPath: saltPath)) == saltBefore)
        #expect(try store.ingest([beforeOptOut, duringOptOut]) == 0)
        #expect(try store.load().count == 1)
        #expect(try Data(contentsOf: URL(fileURLWithPath: dataPath)) == dataBefore)

        // The cutoff gates ingest only: the read-only CLI still exports the pre-opt-out row.
        let cli = DshBarCommand.run(arguments: ["history", "--json"],
                                    environment: ["DSHBAR_HISTORY_DIR": dir],
                                    wallClock: { wall }, calendar: calendar)
        #expect(cli.exitCode == 0)
        #expect(try json(cli.standardOutput)["count"] as? Int == 1)
        #expect(try Data(contentsOf: URL(fileURLWithPath: dataPath)) == dataBefore)

        // A completion settling after re-enable is recorded and reuses the existing salt.
        wall = base + 11_000
        uptime = 21_000
        let afterReEnable = try makeSnapshot(id: "e0-11-1-0000000000000003", turn: 1,
                                             outcome: "completed", ended: 21_000)
        #expect(try store.ingest([afterReEnable]) == 1)
        #expect(try Data(contentsOf: URL(fileURLWithPath: saltPath)) == saltBefore)
        #expect(try store.load().count == 2)

        // Restart honors the persisted boundary and monotonic updates never lower it.
        let restarted = HistoryStore(directory: dir, wallClock: { wall }, uptimeClock: { uptime },
                                     calendar: calendar)
        #expect(try restarted.ingest([beforeOptOut, duringOptOut]) == 0)
        #expect(try restarted.load().count == 2)
        #expect(try restarted.markIgnoreBeforeNow(nowMs: base + 5_000) == base + 10_000)
        #expect(try text("\(dir)/cutoff").trimmingCharacters(in: .whitespacesAndNewlines)
                == "\(base + 10_000)")
    }

    @Test func testConcurrentIngestIsThreadSafeAndAtomic() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let now: UInt64 = 1_800_000_000_000
        let store = HistoryStore(directory: dir, wallClock: { now }, uptimeClock: { 1_000 },
                                 calendar: utcCalendar())
        let snapshots = try (0..<40).map { index in
            try makeSnapshot(id: "90-11-1-\(String(format: "%016x", index))",
                             turn: UInt64(index + 1), ended: 1_000)
        }
        let lock = NSLock()
        var failures = 0
        DispatchQueue.concurrentPerform(iterations: snapshots.count) { index in
            do {
                _ = try store.ingest([snapshots[index]], nowMs: now, nowUptimeMs: 1_000)
            } catch {
                lock.lock()
                failures += 1
                lock.unlock()
            }
        }
        #expect(failures == 0)
        let records = try store.load()
        #expect(records.count == 40)
        #expect(Set(records.map(\.endedAtMs)).count == 1)
        #expect(try mode("\(dir)/history.jsonl") == 0o600)

        // Concurrent duplicate ingests of one key add exactly one row.
        let duplicate = try makeSnapshot(id: "91-11-1-0000000000000001", turn: 5)
        let duplicateLock = NSLock()
        var duplicatesAdded = 0
        DispatchQueue.concurrentPerform(iterations: 12) { _ in
            if let added = try? store.ingest([duplicate], nowMs: now, nowUptimeMs: 1_000) {
                duplicateLock.lock()
                duplicatesAdded += added
                duplicateLock.unlock()
            }
        }
        #expect(duplicatesAdded == 1)
        #expect(try store.load().count == 41)
    }

    // MARK: - Trends and ranges

    @Test func testTrendsComputationFormattingAndMissingValues() {
        let base: UInt64 = 1_000_000
        let records = [
            HistoryRecord(endedAtMs: base, outcome: .completed, durationMs: 4_000,
                          outputTokens: 100, speed: 25, model: "M", project: "P"),
            HistoryRecord(endedAtMs: base + 1, outcome: .error, durationMs: 2_000),
            HistoryRecord(endedAtMs: base + 2, outcome: .interrupted, durationMs: 6_000,
                          outputTokens: 284),
            HistoryRecord(endedAtMs: base + 3, outcome: .maxTokens, durationMs: nil,
                          outputTokens: nil),
            HistoryRecord(endedAtMs: base + 4, outcome: .blocked, durationMs: 8_000),
            HistoryRecord(endedAtMs: base + 5, outcome: .unknown, durationMs: 10_000),
        ]
        let trends = HistoryTrends.compute(from: records)
        #expect(trends.turns == 6)
        // interrupted is a user cancellation and unknown is not confirmed failure:
        // only error, max-tokens and blocked count as errors.
        #expect(trends.errors == 3)
        // Durations sorted: 2000, 4000, 6000, 8000, 10000 -> median 6000.
        #expect(trends.medianDurationMs == 6_000)
        #expect(trends.outputTokens == 384)
        #expect(trends.compactLine() == "Today: 6 turns · 3 errors · median 6s · 384 tokens")
        #expect(trends.accessibilityText().contains("median duration 6s"))
        #expect(trends.accessibilityText().contains("384 output tokens"))
        #expect(!trends.isEmpty)

        // Even count averages the two middle values (floor), missing values ignored.
        let even = [
            HistoryRecord(endedAtMs: 1, outcome: .completed, durationMs: 1_000, outputTokens: 0),
            HistoryRecord(endedAtMs: 2, outcome: .completed, durationMs: 2_001, outputTokens: 0),
        ]
        let evenTrends = HistoryTrends.compute(from: even)
        #expect(evenTrends.medianDurationMs == 1_500)
        #expect(evenTrends.outputTokens == 0) // a reported zero is real, not missing
        #expect(evenTrends.compactLine() == "Today: 2 turns · 0 errors · median 1s · 0 tokens")

        // Missing durations/tokens stay missing and are omitted from the line.
        let missing = HistoryTrends.compute(from: [
            HistoryRecord(endedAtMs: 1, outcome: .completed),
        ])
        #expect(missing.medianDurationMs == nil)
        #expect(missing.outputTokens == nil)
        #expect(missing.compactLine() == "Today: 1 turn · 0 errors")
        #expect(HistoryTrends.compute(from: []).isEmpty)
        #expect(HistoryTrends.compute(from: []).compactLine() == "Today: 0 turns · 0 errors")
    }

    @Test func testInterruptedOutcomesAreNotCountedAsErrors() throws {
        #expect(!HistoryOutcome.completed.isError)
        #expect(!HistoryOutcome.interrupted.isError)
        #expect(!HistoryOutcome.unknown.isError)
        #expect(HistoryOutcome.error.isError)
        #expect(HistoryOutcome.maxTokens.isError)
        #expect(HistoryOutcome.blocked.isError)

        let base: UInt64 = 1_000_000
        let records = [
            HistoryRecord(endedAtMs: base, outcome: .interrupted, durationMs: 1_000),
            HistoryRecord(endedAtMs: base + 1, outcome: .error, durationMs: 2_000),
            HistoryRecord(endedAtMs: base + 2, outcome: .interrupted, durationMs: 3_000),
            HistoryRecord(endedAtMs: base + 3, outcome: .maxTokens),
            HistoryRecord(endedAtMs: base + 4, outcome: .blocked),
            HistoryRecord(endedAtMs: base + 5, outcome: .unknown),
            HistoryRecord(endedAtMs: base + 6, outcome: .completed),
        ]
        #expect(!records[0].isError)
        #expect(records[1].isError)
        let trends = HistoryTrends.compute(from: records)
        #expect(trends.turns == 7)
        #expect(trends.errors == 3)
        #expect(trends.compactLine() == "Today: 7 turns · 3 errors · median 2s")
        #expect(trends.accessibilityText() == "Today: 7 turns, 3 errors, median duration 2s")

        // Store-level mapping keeps interrupted rows distinct from error rows for trends.
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let now: UInt64 = 1_800_000_000_000
        let store = HistoryStore(directory: dir, wallClock: { now }, uptimeClock: { 1_000 },
                                 calendar: utcCalendar())
        let snapshots = [
            try makeSnapshot(id: "f0-11-1-0000000000000001", turn: 1, outcome: "interrupted",
                             ended: 1_000, fields: ["turn_elapsed_ms": 1_000]),
            try makeSnapshot(id: "f0-11-1-0000000000000002", turn: 1, outcome: "error",
                             ended: 1_000, fields: ["turn_elapsed_ms": 2_000]),
            try makeSnapshot(id: "f0-11-1-0000000000000003", turn: 1, outcome: "completed",
                             ended: 1_000),
        ]
        #expect(try store.ingest(snapshots, nowMs: now, nowUptimeMs: 1_000) == 3)
        let storeTrends = try store.trends(for: .today, nowMs: now)
        #expect(storeTrends.turns == 3)
        #expect(storeTrends.errors == 1)
        #expect(storeTrends.medianDurationMs == 1_500)
    }

    @Test func testRangeFiltersUseLocalCalendarBoundaries() throws {
        let calendar = utcCalendar()
        let now = try dateMs("2026-12-15T12:00:00Z")
        let day: UInt64 = 86_400_000
        let todayStart = now - 12 * 3_600_000
        func record(_ ms: UInt64, _ outcome: HistoryOutcome = .completed) -> HistoryRecord {
            HistoryRecord(endedAtMs: ms, outcome: outcome)
        }
        let all = [
            record(todayStart), // today, start inclusive
            record(todayStart + day - 1), // today, last ms
            record(todayStart - 1), // yesterday 23:59:59.999
            record(todayStart - 6 * day), // 7d window start
            record(todayStart - 7 * day), // outside 7d
            record(todayStart - 29 * day), // 30d window start
            record(todayStart - 30 * day), // outside 30d
            record(todayStart - 89 * day), // 90d window start
            record(todayStart - 90 * day), // outside 90d
        ]
        #expect(HistoryRange.all.filter(all, nowMs: now, calendar: calendar).count == 9)
        #expect(HistoryRange.today.filter(all, nowMs: now, calendar: calendar).map(\.endedAtMs)
                == [todayStart, todayStart + day - 1])
        #expect(HistoryRange.last7Days.filter(all, nowMs: now, calendar: calendar).count == 4)
        #expect(HistoryRange.last30Days.filter(all, nowMs: now, calendar: calendar).count == 6)
        #expect(HistoryRange.last90Days.filter(all, nowMs: now, calendar: calendar).count == 8)
        // Ranges preserve input (insertion) order.
        #expect(HistoryRange.today.filter(Array(all.reversed()), nowMs: now, calendar: calendar).map(\.endedAtMs)
                == [todayStart + day - 1, todayStart])
        #expect(HistoryRange.allCases.map(\.rawValue) == ["today", "7d", "30d", "90d", "all"])

        // Injected time zone: 00:30 in Madrid is still the previous day in UTC.
        let madrid = fixedCalendar(TimeZone(identifier: "Europe/Madrid")!)
        let localNow = try dateMs("2026-12-15T00:30:00+01:00")
        let beforeLocalMidnight = try dateMs("2026-12-14T23:59:00+01:00")
        let atLocalMidnight = try dateMs("2026-12-15T00:00:00+01:00")
        let zoneRecords = [record(beforeLocalMidnight), record(atLocalMidnight)]
        #expect(HistoryRange.today.filter(zoneRecords, nowMs: localNow, calendar: madrid)
                .map(\.endedAtMs) == [atLocalMidnight])
        #expect(HistoryRange.today.filter(zoneRecords, nowMs: localNow, calendar: utcCalendar())
                .map(\.endedAtMs) == [beforeLocalMidnight, atLocalMidnight])

        // Day lights-saving boundary: 2026-03-29 in Madrid is 23 hours long.
        let dstNow = try dateMs("2026-03-29T12:00:00+02:00")
        let dstStart = try dateMs("2026-03-29T00:00:00+01:00")
        let dstEndExclusive = try dateMs("2026-03-30T00:00:00+02:00")
        let dstRecords = [record(dstStart), record(dstEndExclusive - 1), record(dstEndExclusive)]
        #expect(HistoryRange.today.filter(dstRecords, nowMs: dstNow, calendar: madrid).count == 2)
        #expect(HistoryRange.last7Days.filter(dstRecords, nowMs: dstNow, calendar: madrid).count == 2)
    }

    @Test func testStoreTrendsTodayUsesInjectedClockAndCalendar() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let calendar = utcCalendar()
        let now = try dateMs("2026-12-15T12:00:00Z")
        let yesterday = now - 86_400_000
        var wall = yesterday
        let store = HistoryStore(directory: dir, wallClock: { wall }, uptimeClock: { 1_000 },
                                 calendar: calendar)
        #expect(try store.ingest([
            try makeSnapshot(id: "a0-11-1-0000000000000001", turn: 1, outcome: "completed",
                             ended: 1_000, fields: ["turn_elapsed_ms": 4_000, "output_tokens": 100]),
            try makeSnapshot(id: "a0-11-1-0000000000000002", turn: 2, outcome: "error",
                             ended: 1_000, fields: ["turn_elapsed_ms": 2_000]),
        ], nowMs: yesterday, nowUptimeMs: 1_000) == 2)
        wall = now
        #expect(try store.ingest([
            try makeSnapshot(id: "a0-11-1-0000000000000001", turn: 3, outcome: "completed",
                             ended: 1_000, fields: ["turn_elapsed_ms": 6_000, "output_tokens": 50]),
        ], nowMs: now, nowUptimeMs: 1_000) == 1)
        let today = try store.trends(for: .today, nowMs: now)
        #expect(today.turns == 1)
        #expect(today.errors == 0)
        #expect(today.medianDurationMs == 6_000)
        #expect(today.outputTokens == 50)
        let week = try store.trends(for: .last7Days, nowMs: now)
        #expect(week.turns == 3)
        #expect(week.errors == 1)
        #expect(week.outputTokens == 150)
        #expect(try store.trends(for: .all, nowMs: now).turns == 3)
    }

    // MARK: - CLI history export

    @Test func testCLIHistoryExportJSONRangeTextAndReadOnlyBehavior() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let calendar = utcCalendar()
        let now = try dateMs("2026-12-15T12:00:00Z")
        let day: UInt64 = 86_400_000
        let store = HistoryStore(directory: dir, wallClock: { now }, uptimeClock: { 1_000 },
                                 calendar: calendar)
        let todayA = try makeSnapshot(id: "b0-11-1-0000000000000001", turn: 1,
                                      outcome: "completed", ended: 1_000, fields: [
                                          "turn_elapsed_ms": 4_000, "output_tokens": 120,
                                          "tokens_per_second": 42.5,
                                          "throughput_kind": "completed_call",
                                          "model": "Model One", "project": "/tmp/Alpha",
                                      ])
        let todayB = try makeSnapshot(id: "b0-11-1-0000000000000002", turn: 2,
                                      outcome: "error", ended: 1_000, fields: [
                                          "turn_elapsed_ms": 2_000, "model": "Model Two",
                                      ])
        let sixDaysAgo = try makeSnapshot(id: "b0-11-1-0000000000000003", turn: 3,
                                          outcome: "completed", ended: 1_000, fields: [
                                              "turn_elapsed_ms": 3_000, "output_tokens": 80,
                                          ])
        let twentyDaysAgo = try makeSnapshot(id: "b0-11-1-0000000000000004", turn: 4,
                                             outcome: "blocked", ended: 1_000)
        let sixtyDaysAgo = try makeSnapshot(id: "b0-11-1-0000000000000005", turn: 5,
                                            outcome: "interrupted", ended: 1_000)
        #expect(try store.ingest([todayA], nowMs: now - 3_600_000, nowUptimeMs: 1_000) == 1)
        #expect(try store.ingest([todayB], nowMs: now - 1_800_000, nowUptimeMs: 1_000) == 1)
        #expect(try store.ingest([sixDaysAgo], nowMs: now - UInt64(6 * day), nowUptimeMs: 1_000) == 1)
        #expect(try store.ingest([twentyDaysAgo], nowMs: now - UInt64(20 * day), nowUptimeMs: 1_000) == 1)
        #expect(try store.ingest([sixtyDaysAgo], nowMs: now - UInt64(60 * day), nowUptimeMs: 1_000) == 1)

        let env = ["DSHBAR_HISTORY_DIR": dir]
        let all = DshBarCommand.run(arguments: ["history", "--json"], environment: env,
                                    wallClock: { now }, calendar: calendar)
        #expect(all.exitCode == 0)
        let allObject = try json(all.standardOutput)
        #expect(allObject["schema_version"] as? Int == 1)
        #expect(allObject["range"] as? String == "all")
        #expect(allObject["count"] as? Int == 5)
        let turns = try #require(allObject["turns"] as? [[String: Any]])
        #expect(turns.count == 5)
        // Oldest first (insertion order); optional fields omitted consistently.
        let first = turns[0]
        #expect(first["ended_at_ms"] as? Int == Int(now - 3_600_000))
        #expect(first["outcome"] as? String == "completed")
        #expect(first["duration_ms"] as? Int == 4_000)
        #expect(first["output_tokens"] as? Int == 120)
        #expect(first["speed"] as? Double == 42.5)
        #expect(first["model"] as? String == "Model One")
        #expect(first["project"] as? String == "Alpha")
        #expect(first["key_hash"] == nil)
        let errorTurn = turns[1]
        #expect(errorTurn["outcome"] as? String == "error")
        #expect(errorTurn["output_tokens"] == nil)
        #expect(errorTurn["speed"] == nil)
        #expect(errorTurn["project"] == nil)
        let blocked = turns[3]
        #expect(blocked["outcome"] as? String == "blocked")
        #expect(blocked["duration_ms"] == nil)
        #expect(blocked["output_tokens"] == nil)
        let summary = try #require(allObject["summary"] as? [String: Any])
        #expect(summary["turns"] as? Int == 5)
        // error + blocked; interrupted is not an error.
        #expect(summary["errors"] as? Int == 2)
        #expect(summary["output_tokens"] as? Int == 200)
        #expect(summary["median_duration_ms"] as? Int == 3_000)

        let today = DshBarCommand.run(arguments: ["history", "--json", "--range", "today"],
                                      environment: env, wallClock: { now }, calendar: calendar)
        #expect(today.exitCode == 0)
        let todayObject = try json(today.standardOutput)
        #expect(todayObject["range"] as? String == "today")
        #expect(todayObject["count"] as? Int == 2)
        let todayTurns = try #require(todayObject["turns"] as? [[String: Any]])
        #expect(todayTurns.compactMap { $0["outcome"] as? String } == ["completed", "error"])
        let todaySummary = try #require(todayObject["summary"] as? [String: Any])
        #expect(todaySummary["turns"] as? Int == 2)
        #expect(todaySummary["errors"] as? Int == 1)
        #expect(todaySummary["median_duration_ms"] as? Int == 3_000)
        #expect(todaySummary["output_tokens"] as? Int == 120)

        let sevenDays = DshBarCommand.run(arguments: ["history", "--json", "--range=7d"],
                                          environment: env, wallClock: { now }, calendar: calendar)
        #expect(sevenDays.exitCode == 0)
        #expect(try json(sevenDays.standardOutput)["count"] as? Int == 3)
        let thirtyDays = DshBarCommand.run(arguments: ["history", "--json", "--range", "30d"],
                                           environment: env, wallClock: { now }, calendar: calendar)
        #expect(try json(thirtyDays.standardOutput)["count"] as? Int == 4)
        let ninetyDays = DshBarCommand.run(arguments: ["history", "--json", "--range", "90d"],
                                           environment: env, wallClock: { now }, calendar: calendar)
        #expect(try json(ninetyDays.standardOutput)["count"] as? Int == 5)

        let textResult = DshBarCommand.run(arguments: ["history", "--range", "today"],
                                           environment: env, wallClock: { now }, calendar: calendar)
        #expect(textResult.exitCode == 0)
        #expect(textResult.standardOutput.contains("History (today): 2 turns · 1 error · median 3s · 120 tokens"))
        #expect(textResult.standardOutput.contains("completed"))
        #expect(textResult.standardOutput.contains("Model One"))
        #expect(textResult.standardOutput.contains("Alpha"))

        // The CLI is read-only: even a corrupt partial trailing line is skipped in memory
        // without compacting or otherwise writing the shared store.
        let dataPath = "\(dir)/history.jsonl"
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: dataPath))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"v\":1".utf8))
        try handle.close()
        let corruptedBefore = try Data(contentsOf: URL(fileURLWithPath: dataPath))
        let afterCorrupt = DshBarCommand.run(arguments: ["history", "--json"], environment: env,
                                             wallClock: { now }, calendar: calendar)
        #expect(afterCorrupt.exitCode == 0)
        #expect(try json(afterCorrupt.standardOutput)["count"] as? Int == 5)
        #expect(try Data(contentsOf: URL(fileURLWithPath: dataPath)) == corruptedBefore)
    }

    @Test func testCLIHistoryEmptyAndStrictArguments() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let emptyDir = root.appendingPathComponent("EmptyHistory").path
        let env = ["DSHBAR_HISTORY_DIR": emptyDir]
        let fixedNow: UInt64 = 1_800_000_000_000
        let jsonResult = DshBarCommand.run(arguments: ["history", "--json"], environment: env,
                                           wallClock: { fixedNow }, calendar: utcCalendar())
        #expect(jsonResult.exitCode == 0)
        let object = try json(jsonResult.standardOutput)
        #expect(object["schema_version"] as? Int == 1)
        #expect(object["range"] as? String == "all")
        #expect(object["count"] as? Int == 0)
        #expect((object["turns"] as? [Any])?.isEmpty == true)
        let summary = try #require(object["summary"] as? [String: Any])
        #expect(summary["turns"] as? Int == 0)
        #expect(summary["errors"] as? Int == 0)
        #expect(summary["median_duration_ms"] == nil)
        #expect(summary["output_tokens"] == nil)
        #expect(!manager.fileExists(atPath: emptyDir), "history command must not create the store")

        let textResult = DshBarCommand.run(arguments: ["history"], environment: env,
                                           wallClock: { fixedNow }, calendar: utcCalendar())
        #expect(textResult.exitCode == 0)
        #expect(textResult.standardOutput == "No recorded turns\n")

        for arguments in [
            ["history", "--range", "bogus"],
            ["history", "--range"],
            ["history", "--range="],
            ["history", "--range", "today", "--range", "all"],
            ["history", "--bogus"],
            ["history", "extra"],
            ["history", "--json", "--json"],
            ["history", "-j"],
        ] {
            let result = DshBarCommand.run(arguments: arguments, environment: env,
                                           wallClock: { fixedNow }, calendar: utcCalendar())
            #expect(result.exitCode == 1, "\(arguments)")
            #expect(!result.standardError.isEmpty, "\(arguments)")
            #expect(result.standardOutput.isEmpty, "\(arguments)")
        }
    }

    // MARK: - Diagnostics and preferences

    @Test func testDiagnosticsReportHistoryRowsAndBytes() throws {
        let root = try makeRoot()
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("History").path
        let statusDir = root.appendingPathComponent("status").path
        try manager.createDirectory(atPath: statusDir, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: statusDir)
        let now: UInt64 = 1_800_000_000_000
        let store = HistoryStore(directory: dir, wallClock: { now }, uptimeClock: { 1_000 },
                                 calendar: utcCalendar())
        #expect(try store.ingest([
            try makeSnapshot(id: "c0-11-1-0000000000000001", turn: 1),
            try makeSnapshot(id: "c0-11-1-0000000000000002", turn: 2, outcome: "error"),
        ], nowMs: now, nowUptimeMs: 1_000) == 2)
        let bytes = try store.readOnlyDiagnostics().bytes
        let env = ["DSHBAR_HISTORY_DIR": dir, "DSHBAR_STATUS_DIR": statusDir]

        let cliJSON = DshBarCommand.run(arguments: ["diagnostics", "--json"], environment: env,
                                        appVersion: "0.2.0", wallClock: { now },
                                        calendar: utcCalendar())
        #expect(cliJSON.exitCode == 0)
        let object = try json(cliJSON.standardOutput)
        let history = try #require(object["history"] as? [String: Any])
        #expect(history["rows"] as? Int == 2)
        #expect(history["bytes"] as? Int == Int(bytes))

        let cliText = DshBarCommand.run(arguments: ["diagnostics"], environment: env,
                                        appVersion: "0.2.0", wallClock: { now },
                                        calendar: utcCalendar())
        #expect(cliText.exitCode == 0)
        #expect(cliText.standardOutput.contains("History: 2 turns, \(bytes) bytes"))

        let summary = DiagnosticsSummary(appVersion: "0.2.0", sources: [], liveSessionCount: 0,
                                         historyRowCount: 2, historyFileBytes: bytes)
        #expect(summary.historySummaryText == "2 turns, \(bytes) bytes")
        #expect(summary.redactedText(nowMs: 0).contains("History: 2 turns, \(bytes) bytes"))
        let noHistory = DiagnosticsSummary(appVersion: "0.2.0", sources: [], liveSessionCount: 0)
        #expect(noHistory.historySummaryText == nil)
        #expect(!noHistory.redactedText(nowMs: 0).contains("History:"))
    }

    @Test func testPreferencesHistoryEnabledDefaultsOffAndRoundTrips() throws {
        #expect(!Preferences.default.historyEnabled)
        #expect(!Preferences().historyEnabled)

        // Older payloads without the field default to disabled.
        let old = try JSONDecoder().decode(Preferences.self, from: Data(
            #"{"version":1,"showSpeed":false}"#.utf8))
        #expect(!old.historyEnabled)
        #expect(!old.showSpeed)

        let disabled = Preferences(showSpeed: false, historyEnabled: false)
        let disabledEncoded = try JSONEncoder().encode(disabled)
        let disabledObject = try #require(try JSONSerialization.jsonObject(with: disabledEncoded) as? [String: Any])
        #expect(disabledObject["historyEnabled"] as? Bool == false)
        #expect(try JSONDecoder().decode(Preferences.self, from: disabledEncoded) == disabled)

        let enabled = Preferences(showSpeed: false, historyEnabled: true)
        let enabledEncoded = try JSONEncoder().encode(enabled)
        let enabledObject = try #require(try JSONSerialization.jsonObject(with: enabledEncoded) as? [String: Any])
        #expect(enabledObject["historyEnabled"] as? Bool == true)
        #expect(try JSONDecoder().decode(Preferences.self, from: enabledEncoded) == enabled)

        let suite = temporaryDefaultsSuite("dshbar-history-prefs")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { removeDefaultsSuite(defaults, suite) }
        let store = PreferencesStore(defaults: defaults, key: "preferences-history")

        store.save(enabled)
        #expect(store.load() == enabled)
        #expect(store.load().historyEnabled)
        let enabledExport = DshBarCommand.run(arguments: ["preferences", "export"],
                                              preferencesStore: store)
        #expect(enabledExport.exitCode == 0)
        let enabledEnvelope = try json(enabledExport.standardOutput)
        let enabledPrefs = try #require(enabledEnvelope["preferences"] as? [String: Any])
        #expect(enabledPrefs["historyEnabled"] as? Bool == true)

        defaults.removeObject(forKey: store.key)
        let enabledImport = DshBarCommand.run(arguments: ["preferences", "import"],
                                              standardInput: Data(enabledExport.standardOutput.utf8),
                                              preferencesStore: store)
        #expect(enabledImport.exitCode == 0)
        #expect(store.load() == enabled)
        #expect(store.load().historyEnabled)

        store.save(disabled)
        let exported = DshBarCommand.run(arguments: ["preferences", "export"],
                                         preferencesStore: store)
        #expect(exported.exitCode == 0)
        let envelope = try json(exported.standardOutput)
        let prefsObject = try #require(envelope["preferences"] as? [String: Any])
        #expect(prefsObject["historyEnabled"] as? Bool == false)

        defaults.removeObject(forKey: store.key)
        let imported = DshBarCommand.run(arguments: ["preferences", "import"],
                                         standardInput: Data(exported.standardOutput.utf8),
                                         preferencesStore: store)
        #expect(imported.exitCode == 0)
        #expect(store.load() == disabled)
        #expect(!store.load().historyEnabled)

        // A pre-#27 portable payload (no historyEnabled) still imports and defaults off.
        let legacy = Data(#"{"version":1,"preferences":{"version":1,"showSpeed":false}}"#.utf8)
        let legacyImport = DshBarCommand.run(arguments: ["preferences", "import"],
                                             standardInput: legacy, preferencesStore: store)
        #expect(legacyImport.exitCode == 0)
        #expect(!store.load().historyEnabled)
        #expect(!store.load().showSpeed)
    }
}

private extension String {
    func occurrences(of needle: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var search = startIndex
        while let range = self[search...].range(of: needle) {
            count += 1
            search = range.upperBound
        }
        return count
    }
}
