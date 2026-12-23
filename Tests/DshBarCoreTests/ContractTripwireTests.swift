import Foundation
import Testing
@testable import DshBarCore

@Suite
struct ContractTripwireTests {
    private enum FieldEmitter: String {
        case trackerRecord = "plugin/src/tracker.js recordOf"
        case writerEnvelope = "plugin/src/writer.js envelope"
        case readerOnlyV1 = "reader-only/v1"
    }

    /// Documented JS↔Swift record contract: every `Snapshot` CodingKey JSON field and where it
    /// comes from. The test extracts both sides from source and fails if this table, the plugin
    /// or `Snapshot` drift apart. Reader-only/v1 fields are explicitly listed here (currently
    /// none: every Swift CodingKey is emitted by the current v2 plugin).
    private static let documentedContract: [String: FieldEmitter] = [
        // Envelope added by Writer.pump before invoking dshbar-status-writer.
        "version": .writerEnvelope,
        "instance_id": .writerEnvelope,
        "pid": .writerEnvelope,
        "process_start_sec": .writerEnvelope,
        "process_start_usec": .writerEnvelope,
        "revision": .writerEnvelope,
        // Record fields emitted by Tracker.recordOf(shape, now).
        "observed_uptime_ms": .trackerRecord,
        "state": .trackerRecord,
        "source": .trackerRecord,
        "phase_elapsed_ms": .trackerRecord,
        "turn_elapsed_ms": .trackerRecord,
        "turn_ended_uptime_ms": .trackerRecord,
        "tool_label": .trackerRecord,
        "project": .trackerRecord,
        "model": .trackerRecord,
        "reasoning_effort": .trackerRecord,
        "context_percent": .trackerRecord,
        "output_tokens": .trackerRecord,
        "tokens_per_second": .trackerRecord,
        "throughput_kind": .trackerRecord,
        "turn": .trackerRecord,
        "turn_outcome": .trackerRecord,
        "compaction_outcome": .trackerRecord,
        // Snapshot keys decoded by Swift but intentionally never emitted by the v2 plugin:
        // none today. Add an entry here (with a reason comment) only for a documented
        // reader-only/v1 field, e.g. "legacy_key": .readerOnlyV1.
    ]

    /// Representative non-nil values for every Snapshot CodingKey, used to prove each decoded
    /// field survives a decode/encode round trip through `Snapshot`.
    private static let sampleFieldValues: [String: Any] = [
        "version": 2,
        "instance_id": "41-11-1-0123456789abcdef",
        "pid": 41,
        "process_start_sec": 11,
        "process_start_usec": 1,
        "revision": 1,
        "observed_uptime_ms": 1_000,
        "state": "ready",
        "source": "claude-code",
        "phase_elapsed_ms": 100,
        "turn_elapsed_ms": 200,
        "turn_ended_uptime_ms": 300,
        "tool_label": "Bash",
        "project": "demo",
        "model": "deepseek/v4",
        "reasoning_effort": "high",
        "context_percent": 25.5,
        "output_tokens": 128,
        "tokens_per_second": 42.5,
        "throughput_kind": "completed_call",
        "turn": 3,
        "turn_outcome": "completed",
        "compaction_outcome": "completed",
    ]

    @Test func testPluginRecordContractMatchesSnapshotCodingKeys() throws {
        let root = try TripwireSupport.repoRoot()
        let trackerSource = try String(
            contentsOf: root.appendingPathComponent("plugin/src/tracker.js"), encoding: .utf8)
        let writerSource = try String(
            contentsOf: root.appendingPathComponent("plugin/src/writer.js"), encoding: .utf8)
        let statusSource = try String(
            contentsOf: root.appendingPathComponent("Sources/DshBarCore/Status.swift"), encoding: .utf8)

        let trackerFields = try JSFieldScanner.trackerRecordFields(inTrackerSource: trackerSource)
        let writerFields = try JSFieldScanner.writerEnvelopeFields(inWriterSource: writerSource)
        let swiftFields = try SwiftSnapshotScanner.codingKeyFieldNames(inStatusSource: statusSource)
        let emitted = trackerFields.union(writerFields)

        let documented = Self.documentedContract
        let documentedKeys = Set(documented.keys)
        let readerOnly = Set(documented.filter { $0.value == .readerOnlyV1 }.keys)
        let expectedTracker = Set(documented.filter { $0.value == .trackerRecord }.keys)
        let expectedWriter = Set(documented.filter { $0.value == .writerEnvelope }.keys)

        #expect(trackerFields == expectedTracker,
                "recordOf fields drifted from documented table; added \(trackerFields.subtracting(expectedTracker).sorted()), removed \(expectedTracker.subtracting(trackerFields).sorted())")
        #expect(writerFields == expectedWriter,
                "writer envelope fields drifted from documented table; added \(writerFields.subtracting(expectedWriter).sorted()), removed \(expectedWriter.subtracting(writerFields).sorted())")
        #expect(swiftFields == documentedKeys,
                "Snapshot CodingKeys drifted from documented table; added \(swiftFields.subtracting(documentedKeys).sorted()), removed \(documentedKeys.subtracting(swiftFields).sorted())")
        #expect(trackerFields.intersection(writerFields).isEmpty,
                "recordOf and writer claim the same fields: \(trackerFields.intersection(writerFields).sorted())")
        #expect(readerOnly.isDisjoint(with: emitted),
                "plugin now emits fields documented as reader-only/v1: \(readerOnly.intersection(emitted).sorted())")

        let silentlyIgnored = emitted.subtracting(swiftFields)
        #expect(silentlyIgnored.isEmpty,
                "plugin emits fields Snapshot silently ignores: \(silentlyIgnored.sorted().joined(separator: ", "))")
        let missingFromPlugin = swiftFields.subtracting(emitted).subtracting(readerOnly)
        #expect(missingFromPlugin.isEmpty,
                "Snapshot decodes fields the plugin never emits and that are not documented reader-only/v1: \(missingFromPlugin.sorted().joined(separator: ", "))")

        let sampleKeys = Set(Self.sampleFieldValues.keys)
        #expect(sampleKeys == swiftFields,
                "sampleFieldValues must cover every Snapshot CodingKey; missing \(swiftFields.subtracting(sampleKeys).sorted()), extra \(sampleKeys.subtracting(swiftFields).sorted())")

        // Decode a full v2 record carrying every emitted field and verify each one maps to an
        // observable Snapshot property (round-trip encode preserves every key and value).
        let data = try JSONSerialization.data(withJSONObject: Self.sampleFieldValues)
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        let encoded = try JSONEncoder().encode(snapshot)
        let encodedJSON = try JSONSerialization.jsonObject(with: encoded)
        let encodedObject = try #require(encodedJSON as? [String: Any])
        #expect(Set(encodedObject.keys) == swiftFields,
                "Snapshot encode/decode lost keys: missing \(swiftFields.subtracting(encodedObject.keys).sorted()), extra \(Set(encodedObject.keys).subtracting(swiftFields).sorted())")
        for key in swiftFields.sorted() {
            #expect(Self.jsonValuesEqual(encodedObject[key], Self.sampleFieldValues[key]),
                    "Snapshot field \(key) did not decode/encode its value")
        }
        #expect(snapshot.id == "41-11-1-0123456789abcdef")
        #expect(snapshot.state == .ready)
    }

    @Test func testContractScannerRejectsSpreadAndComputedProperties() throws {
        let spreadRecord = """
        function recordOf(shape, now) {
          const record = { observed_uptime_ms: now, ...shape }
          return record
        }
        """
        try expectTripwire(spreadRecord, trackerSource: true, contains: "Spread")

        let computedRecord = """
        function recordOf(shape, now) {
          const key = 'state'
          const record = { observed_uptime_ms: now, [key]: shape.state }
          return record
        }
        """
        try expectTripwire(computedRecord, trackerSource: true, contains: "Computed")

        let computedAccessor = """
        function recordOf(shape, now) {
          const key = 'state'
          const record = { observed_uptime_ms: now, get [key]() { return shape.state } }
          return record
        }
        """
        try expectTripwire(computedAccessor, trackerSource: true, contains: "Unsupported")

        let computedAssignment = """
        function recordOf(shape, now) {
          const record = { observed_uptime_ms: now }
          const key = 'state'
          record[key] = shape.state
          return record
        }
        """
        try expectTripwire(computedAssignment, trackerSource: true, contains: "Computed property assignment")

        let objectAssign = """
        function recordOf(shape, now) {
          const record = { observed_uptime_ms: now }
          Object.assign(record, { state: shape.state })
          return record
        }
        """
        try expectTripwire(objectAssign, trackerSource: true, contains: "Object.assign")

        let plainRecord = """
        function recordOf(shape, now) {
          const record = { observed_uptime_ms: now, state: shape.state }
          return record
        }
        """
        #expect(try JSFieldScanner.trackerRecordFields(inTrackerSource: plainRecord)
                == ["observed_uptime_ms", "state"])

        // The writer envelope has one intentional dynamic spread: the tracker record body
        // produced by job(). Any other spread or computed property must trip the scanner.
        let allowedEnvelope = """
        const body = JSON.stringify({ version: 2, instance_id: id, revision, ...job() })
        """
        #expect(try JSFieldScanner.writerEnvelopeFields(inWriterSource: allowedEnvelope)
                == ["version", "instance_id", "revision"])

        let extraSpreadEnvelope = """
        const body = JSON.stringify({ version: 2, instance_id: id, ...job(), ...extra })
        """
        try expectTripwire(extraSpreadEnvelope, trackerSource: false, contains: "Spread")

        let unknownSpreadEnvelope = """
        const body = JSON.stringify({ version: 2, instance_id: id, ...extra })
        """
        try expectTripwire(unknownSpreadEnvelope, trackerSource: false, contains: "Spread")

        let computedEnvelope = """
        const body = JSON.stringify({ version: 2, instance_id: id, [key]: value })
        """
        try expectTripwire(computedEnvelope, trackerSource: false, contains: "Computed")
    }

    private func expectTripwire(_ source: String, trackerSource: Bool,
                                contains expected: String) throws {
        do {
            if trackerSource {
                _ = try JSFieldScanner.trackerRecordFields(inTrackerSource: source)
            } else {
                _ = try JSFieldScanner.writerEnvelopeFields(inWriterSource: source)
            }
            Issue.record("Expected JS contract scanner to reject source: \(source)")
        } catch let failure as TripwireFailure {
            #expect(failure.description.contains(expected),
                    "Expected '\(expected)' in scanner failure, got: \(failure.description)")
        }
    }

    private static func jsonValuesEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case let (left as String, right as String):
            return left == right
        case let (left as NSNumber, right as NSNumber):
            return left.doubleValue == right.doubleValue
        case let (left as [Any], right as [Any]):
            return left.count == right.count && zip(left, right).allSatisfy { jsonValuesEqual($0, $1) }
        case let (left as [String: Any], right as [String: Any]):
            return Set(left.keys) == Set(right.keys)
                && left.allSatisfy { jsonValuesEqual($0.value, right[$0.key]) }
        case (nil, nil):
            return true
        default:
            return false
        }
    }
}

/// Extracts the fields `Tracker.recordOf` can emit and the envelope `Writer.pump` adds,
/// scanning the JavaScript source rather than executing it.
private enum JSFieldScanner {
    private enum Token: Equatable {
        case identifier(String)
        case string(String)
        case punctuation(Character)
        case other
    }

    static func trackerRecordFields(inTrackerSource source: String) throws -> Set<String> {
        let tokens = try tokenize(source)
        let body = try functionBody(named: "recordOf", in: tokens)
        var fields = try recordLiteralKeys(in: body)
        fields.formUnion(try putCallFields(in: body))
        fields.formUnion(try recordAssignmentFields(in: body))
        guard !fields.isEmpty else {
            throw TripwireFailure.message("Scanned recordOf but found no record fields")
        }
        return fields
    }

    static func writerEnvelopeFields(inWriterSource source: String) throws -> Set<String> {
        let tokens = try tokenize(source)
        var envelope: Set<String>?
        var index = 0
        while index < tokens.count {
            if tokens[index] == .identifier("JSON"),
               index + 3 < tokens.count,
               tokens[index + 1] == .punctuation("."),
               tokens[index + 2] == .identifier("stringify"),
               tokens[index + 3] == .punctuation("("),
               index + 4 < tokens.count,
               tokens[index + 4] == .punctuation("{") {
                let keys = try objectLiteralKeys(in: tokens, openBraceIndex: index + 4,
                                                 allowRecordBodySpread: true)
                if keys.contains("version") && keys.contains("instance_id") {
                    guard envelope == nil else {
                        throw TripwireFailure.message(
                            "Found more than one JSON.stringify record envelope in writer.js")
                    }
                    envelope = keys
                }
            }
            index += 1
        }
        guard let envelope else {
            throw TripwireFailure.message(
                "Could not find the JSON.stringify({ ... }) record envelope in writer.js")
        }
        return envelope
    }

    private static func functionBody(named name: String, in tokens: [Token]) throws -> [Token] {
        var index = 0
        while index < tokens.count {
            guard tokens[index] == .identifier("function"),
                  index + 1 < tokens.count,
                  tokens[index + 1] == .identifier(name) else {
                index += 1
                continue
            }
            var cursor = index + 2
            guard cursor < tokens.count, tokens[cursor] == .punctuation("(") else {
                throw TripwireFailure.message("Could not parse parameters of \(name)")
            }
            var depth = 0
            while cursor < tokens.count {
                if tokens[cursor] == .punctuation("(") { depth += 1 }
                if tokens[cursor] == .punctuation(")") {
                    depth -= 1
                    if depth == 0 {
                        cursor += 1
                        break
                    }
                }
                cursor += 1
            }
            guard cursor < tokens.count, tokens[cursor] == .punctuation("{") else {
                throw TripwireFailure.message("Could not find body of function \(name)")
            }
            let open = cursor
            depth = 0
            while cursor < tokens.count {
                if tokens[cursor] == .punctuation("{") { depth += 1 }
                if tokens[cursor] == .punctuation("}") {
                    depth -= 1
                    if depth == 0 {
                        return Array(tokens[(open + 1)..<cursor])
                    }
                }
                cursor += 1
            }
            throw TripwireFailure.message("Unterminated body of function \(name)")
        }
        throw TripwireFailure.message("Could not find function \(name) in JS source")
    }

    private static func recordLiteralKeys(in body: [Token]) throws -> Set<String> {
        var index = 0
        while index + 2 < body.count {
            if body[index] == .identifier("record"),
               body[index + 1] == .punctuation("="),
               body[index + 2] == .punctuation("{") {
                return try objectLiteralKeys(in: body, openBraceIndex: index + 2)
            }
            index += 1
        }
        throw TripwireFailure.message("Could not find `record = { ... }` in recordOf")
    }

    private static func putCallFields(in body: [Token]) throws -> Set<String> {
        var fields: Set<String> = []
        var index = 0
        while index < body.count {
            if body[index] == .identifier("put"),
               index + 1 < body.count,
               body[index + 1] == .punctuation("(") {
                guard index + 2 < body.count else {
                    throw TripwireFailure.message("Malformed put(...) call in recordOf")
                }
                guard case .string(let name) = body[index + 2] else {
                    throw TripwireFailure.message(
                        "put(...) field name must be a string literal so the contract can be scanned")
                }
                fields.insert(name)
            }
            index += 1
        }
        return fields
    }

    /// The only sanctioned dynamic record write is the local `put` helper:
    /// `const put = (name, value) => { ... record[name] = value }`. Its call sites are
    /// separately constrained to string-literal field names by `putCallFields`.
    private static func putHelperDynamicKey(in body: [Token]) -> (param: String, body: Range<Int>)? {
        var index = 0
        while index + 6 < body.count {
            guard body[index] == .identifier("const"),
                  body[index + 1] == .identifier("put"),
                  body[index + 2] == .punctuation("="),
                  body[index + 3] == .punctuation("("),
                  case .identifier(let param) = body[index + 4] else {
                index += 1
                continue
            }
            guard let closeParen = matchingPunctuation(in: body, openIndex: index + 3, open: "(", close: ")"),
                  closeParen + 3 < body.count,
                  body[closeParen + 1] == .punctuation("="),
                  body[closeParen + 2] == .punctuation(">"),
                  body[closeParen + 3] == .punctuation("{"),
                  let closeBrace = matchingPunctuation(in: body, openIndex: closeParen + 3, open: "{", close: "}") else {
                index += 1
                continue
            }
            return (param, (closeParen + 4)..<closeBrace)
        }
        return nil
    }

    private static func matchingPunctuation(in body: [Token], openIndex: Int,
                                            open: Character, close: Character) -> Int? {
        var depth = 0
        var cursor = openIndex
        while cursor < body.count {
            if body[cursor] == .punctuation(open) { depth += 1 }
            if body[cursor] == .punctuation(close) {
                depth -= 1
                if depth == 0 { return cursor }
            }
            cursor += 1
        }
        return nil
    }

    private static func recordAssignmentFields(in body: [Token]) throws -> Set<String> {
        var fields: Set<String> = []
        let putHelper = putHelperDynamicKey(in: body)
        var index = 0
        while index < body.count {
            // Reject Object.assign(record, ...) as a bypass of the record-literal scanner.
            if body[index] == .identifier("Object"),
               index + 4 < body.count,
               body[index + 1] == .punctuation("."),
               body[index + 2] == .identifier("assign"),
               body[index + 3] == .punctuation("("),
               body[index + 4] == .identifier("record") {
                throw TripwireFailure.message(
                    "Object.assign(record, ...) mutation is not allowed in JS contract scan")
            }
            if body[index] == .identifier("record") {
                if index + 3 < body.count,
                   body[index + 1] == .punctuation("."),
                   case .identifier(let name) = body[index + 2],
                   body[index + 3] == .punctuation("=") {
                    fields.insert(name)
                } else if index + 2 < body.count,
                          body[index + 1] == .punctuation("["),
                          let close = matchingBracket(in: body, openIndex: index + 1) {
                    let after = close + 1
                    if after < body.count, body[after] == .punctuation("=") {
                        let keyTokens = Array(body[(index + 2)..<close])
                        if keyTokens.count == 1, case .string(let name) = keyTokens[0] {
                            fields.insert(name)
                        } else if let putHelper,
                                  putHelper.body.contains(index),
                                  keyTokens == [.identifier(putHelper.param)] {
                            // Sanctioned put helper: field names are validated from its
                            // literal put('...') call sites above.
                        } else {
                            throw TripwireFailure.message(
                                "Computed property assignment on record[...] is not allowed in JS contract scan: \(render(keyTokens))")
                        }
                    }
                }
            }
            index += 1
        }
        return fields
    }

    private static func matchingBracket(in body: [Token], openIndex: Int) -> Int? {
        var depth = 0
        var cursor = openIndex
        while cursor < body.count {
            if body[cursor] == .punctuation("[") { depth += 1 }
            if body[cursor] == .punctuation("]") {
                depth -= 1
                if depth == 0 { return cursor }
            }
            cursor += 1
        }
        return nil
    }

    /// Parses a `{ ... }` literal starting at `openBraceIndex`; top-level shorthand and
    /// `key: value` properties become keys. Spread and computed properties are rejected
    /// (never silently skipped), except for the writer envelope's exact `...job()` record
    /// body spread when `allowRecordBodySpread` is set.
    private static func objectLiteralKeys(in tokens: [Token], openBraceIndex: Int,
                                          allowRecordBodySpread: Bool = false) throws -> Set<String> {
        var segments: [[Token]] = []
        var current: [Token] = []
        var depth = 0
        var index = openBraceIndex + 1
        while index < tokens.count {
            let token = tokens[index]
            if case .punctuation(let character) = token {
                switch character {
                case "{", "[", "(":
                    depth += 1
                    current.append(token)
                case "}":
                    if depth == 0 {
                        if !current.isEmpty { segments.append(current) }
                        return try keys(from: segments, allowRecordBodySpread: allowRecordBodySpread)
                    }
                    depth -= 1
                    current.append(token)
                case "]", ")":
                    depth = max(0, depth - 1)
                    current.append(token)
                case ",":
                    if depth == 0 {
                        if !current.isEmpty {
                            segments.append(current)
                            current = []
                        }
                    } else {
                        current.append(token)
                    }
                default:
                    current.append(token)
                }
            } else {
                current.append(token)
            }
            index += 1
        }
        throw TripwireFailure.message("Unterminated object literal in JS contract scan")
    }

    private static func keys(from segments: [[Token]], allowRecordBodySpread: Bool) throws -> Set<String> {
        var keys: Set<String> = []
        for segment in segments {
            guard let first = segment.first else { continue }
            if isSpread(segment) {
                guard allowRecordBodySpread, isRecordBodySpread(segment) else {
                    throw TripwireFailure.message(
                        "Spread property is not allowed in the scanned JS object literal: \(render(segment))")
                }
                // The writer envelope's documented ...job() spreads the tracker record body,
                // whose keys are scanned separately from recordOf.
            } else if first == .punctuation("[") {
                throw TripwireFailure.message(
                    "Computed property is not allowed in the scanned JS object literal: \(render(segment))")
            } else {
                switch first {
                case .identifier(let key):
                    guard segment.count == 1
                            || (segment.count >= 2 && segment[1] == .punctuation(":")) else {
                        throw TripwireFailure.message(
                            "Unsupported object literal property form in JS contract scan: \(render(segment))")
                    }
                    keys.insert(key)
                case .string(let key):
                    guard segment.count >= 2, segment[1] == .punctuation(":") else {
                        throw TripwireFailure.message(
                            "Unsupported object literal property form in JS contract scan: \(render(segment))")
                    }
                    keys.insert(key)
                default:
                    throw TripwireFailure.message(
                        "Unsupported object literal property in JS contract scan: \(render(segment))")
                }
            }
        }
        return keys
    }

    private static func isSpread(_ segment: [Token]) -> Bool {
        segment.count >= 3
            && segment[0] == .punctuation(".")
            && segment[1] == .punctuation(".")
            && segment[2] == .punctuation(".")
    }

    private static func isRecordBodySpread(_ segment: [Token]) -> Bool {
        segment == [
            .punctuation("."), .punctuation("."), .punctuation("."),
            .identifier("job"), .punctuation("("), .punctuation(")"),
        ]
    }

    private static func render(_ segment: [Token]) -> String {
        segment.map { token in
            switch token {
            case .identifier(let value), .string(let value): return value
            case .punctuation(let character): return String(character)
            case .other: return "?"
            }
        }.joined(separator: " ")
    }

    private static func tokenize(_ source: String) throws -> [Token] {
        let characters = Array(source)
        var tokens: [Token] = []
        var index = 0

        func isIdentifierStart(_ character: Character) -> Bool {
            character == "_" || character == "$" || character.isLetter
        }
        func isIdentifierPart(_ character: Character) -> Bool {
            isIdentifierStart(character) || character.isNumber
        }

        while index < characters.count {
            let character = characters[index]
            if character.isWhitespace {
                index += 1
                continue
            }
            if character == "/", index + 1 < characters.count, characters[index + 1] == "/" {
                index += 2
                while index < characters.count, characters[index] != "\n" { index += 1 }
                continue
            }
            if character == "/", index + 1 < characters.count, characters[index + 1] == "*" {
                index += 2
                while index + 1 < characters.count,
                      !(characters[index] == "*" && characters[index + 1] == "/") { index += 1 }
                index = min(index + 2, characters.count)
                continue
            }
            if character == "'" || character == "\"" {
                let quote = character
                index += 1
                var value = ""
                var closed = false
                while index < characters.count {
                    let next = characters[index]
                    if next == "\\" {
                        index += 1
                        guard index < characters.count else { break }
                        let escaped = characters[index]
                        switch escaped {
                        case "n": value.append("\n")
                        case "r": value.append("\r")
                        case "t": value.append("\t")
                        case "\\": value.append("\\")
                        case "'": value.append("'")
                        case "\"": value.append("\"")
                        default: value.append(escaped)
                        }
                        index += 1
                    } else if next == quote {
                        index += 1
                        closed = true
                        break
                    } else {
                        value.append(next)
                        index += 1
                    }
                }
                guard closed else {
                    throw TripwireFailure.message("Unterminated string literal in JS contract scan")
                }
                tokens.append(.string(value))
                continue
            }
            if character == "`" {
                index += 1
                while index < characters.count {
                    let next = characters[index]
                    if next == "\\" {
                        index += 2
                        continue
                    }
                    if next == "`" {
                        index += 1
                        break
                    }
                    index += 1
                }
                tokens.append(.other)
                continue
            }
            if isIdentifierStart(character) {
                var value = String(character)
                index += 1
                while index < characters.count, isIdentifierPart(characters[index]) {
                    value.append(characters[index])
                    index += 1
                }
                tokens.append(.identifier(value))
                continue
            }
            if character.isNumber {
                index += 1
                while index < characters.count,
                      characters[index].isNumber || characters[index].isLetter
                        || characters[index] == "." || characters[index] == "_" {
                    index += 1
                }
                tokens.append(.other)
                continue
            }
            tokens.append(.punctuation(character))
            index += 1
        }
        return tokens
    }
}

/// Extracts raw JSON field names from `Snapshot.CodingKeys` in `Sources/DshBarCore/Status.swift`.
private enum SwiftSnapshotScanner {
    static func codingKeyFieldNames(inStatusSource source: String) throws -> Set<String> {
        let declaration = try NSRegularExpression(pattern: #"\benum\s+CodingKeys\b[^{]*\{"#)
        let fullRange = NSRange(source.startIndex..., in: source)
        guard let match = declaration.firstMatch(in: source, range: fullRange),
              let matchRange = Range(match.range, in: source) else {
            throw TripwireFailure.message("Could not find Snapshot CodingKeys enum in Status.swift")
        }
        let openBrace = source.index(before: matchRange.upperBound)
        let body = try bracedBody(in: source, openBraceIndex: openBrace)
        let withoutComments = stripComments(from: body)
        let tokenPattern = try NSRegularExpression(pattern: #"[A-Za-z_][A-Za-z0-9_]*|"(?:\\.|[^"\\])*"|=|,"#)
        let ns = withoutComments as NSString
        let tokens = tokenPattern.matches(
            in: withoutComments, range: NSRange(location: 0, length: ns.length)
        ).map { ns.substring(with: $0.range) }

        var keys: Set<String> = []
        var index = 0
        while index < tokens.count {
            guard tokens[index] == "case" else {
                index += 1
                continue
            }
            index += 1
            while index < tokens.count, tokens[index] != "case" {
                if tokens[index] == "," {
                    index += 1
                    continue
                }
                let identifier = tokens[index]
                guard isIdentifier(identifier) else {
                    throw TripwireFailure.message(
                        "Unexpected token in Snapshot CodingKeys: \(identifier)")
                }
                index += 1
                var rawName = identifier
                if index < tokens.count, tokens[index] == "=" {
                    index += 1
                    guard index < tokens.count, tokens[index].hasPrefix("\"") else {
                        throw TripwireFailure.message(
                            "Missing raw string value for CodingKey \(identifier)")
                    }
                    rawName = unquote(tokens[index])
                    index += 1
                }
                keys.insert(rawName)
                if index < tokens.count, tokens[index] == "," { index += 1 }
            }
        }
        guard !keys.isEmpty else {
            throw TripwireFailure.message("Found no CodingKeys cases in Status.swift")
        }
        return keys
    }

    private static func bracedBody(in source: String, openBraceIndex: String.Index) throws -> String {
        var depth = 0
        var index = openBraceIndex
        var inString = false
        var escaped = false
        var lineComment = false
        var blockComment = false
        while index < source.endIndex {
            let character = source[index]
            let next = source.index(after: index)
            if lineComment {
                if character == "\n" { lineComment = false }
                index = next
                continue
            }
            if blockComment {
                if character == "*", next < source.endIndex, source[next] == "/" {
                    blockComment = false
                    index = source.index(after: next)
                    continue
                }
                index = next
                continue
            }
            if inString {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
                index = next
                continue
            }
            if character == "/", next < source.endIndex, source[next] == "/" {
                lineComment = true
                index = source.index(after: next)
                continue
            }
            if character == "/", next < source.endIndex, source[next] == "*" {
                blockComment = true
                index = source.index(after: next)
                continue
            }
            if character == "\"" {
                inString = true
                index = next
                continue
            }
            if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 {
                    return String(source[source.index(after: openBraceIndex)..<index])
                }
            }
            index = next
        }
        throw TripwireFailure.message("Unterminated Snapshot CodingKeys enum")
    }

    private static func stripComments(from source: String) -> String {
        var result = ""
        var index = source.startIndex
        var inString = false
        var escaped = false
        while index < source.endIndex {
            let character = source[index]
            let next = source.index(after: index)
            if inString {
                result.append(character)
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
                index = next
                continue
            }
            if character == "\"" {
                inString = true
                result.append(character)
                index = next
                continue
            }
            if character == "/", next < source.endIndex, source[next] == "/" {
                while index < source.endIndex, source[index] != "\n" {
                    index = source.index(after: index)
                }
                continue
            }
            if character == "/", next < source.endIndex, source[next] == "*" {
                index = source.index(after: next)
                while index < source.endIndex {
                    if source[index] == "*" {
                        let after = source.index(after: index)
                        if after < source.endIndex, source[after] == "/" {
                            index = source.index(after: after)
                            break
                        }
                    }
                    index = source.index(after: index)
                }
                result.append(" ")
                continue
            }
            result.append(character)
            index = next
        }
        return result
    }

    private static func isIdentifier(_ token: String) -> Bool {
        guard let first = token.first, first == "_" || first.isLetter else { return false }
        return token.dropFirst().allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber }
    }

    private static func unquote(_ token: String) -> String {
        guard token.count >= 2, token.first == "\"", token.last == "\"" else { return token }
        let inner = String(token.dropFirst().dropLast())
        return inner
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }
}
