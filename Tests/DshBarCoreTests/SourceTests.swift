import Foundation
import Testing
@testable import DshBarCore

@Suite
struct SourceTests {
    private func snapshot(id: String = "41-11-1-0123456789abcdef", source: String? = nil,
                          project: String? = "Shared Project", model: String? = "Model",
                          pid: Int32 = 41) throws -> Snapshot {
        var fields: [String: Any] = [
            "version": 2, "instance_id": id, "pid": pid,
            "process_start_sec": 11, "process_start_usec": 1,
            "revision": 1, "observed_uptime_ms": 1_000, "state": "ready",
        ]
        if let project { fields["project"] = project }
        if let model { fields["model"] = model }
        if let source { fields["source"] = source }
        return try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    @Test func testLegacyRecordsWithoutSourceResolveToHarness() throws {
        let legacy = try snapshot()
        #expect(legacy.source == nil)
        #expect(legacy.resolvedSource == "harness")
        #expect(legacy.sourceName == "Harness")
        let presentation = legacy.presentation(now: 2_000)
        #expect(presentation.source == "harness")
        #expect(presentation.sourceName == "Harness")
        #expect(presentation.profileDetail == "Model")
        #expect(presentation.profileDetail(includeSource: true) == "Model · Harness")
        #expect(presentation.accessibilityProfile(includeSource: true) == "Project Shared Project, model Model, source Harness")
    }

    @Test func testKnownAndUnknownSourcesDecodeAndPreserve() throws {
        let harness = try snapshot(id: "41-11-1-0123456789abcdef", source: "harness")
        let claude = try snapshot(id: "41-11-1-1111111111111111", source: "claude-code")
        let codex = try snapshot(id: "41-11-1-2222222222222222", source: "codex")
        let custom = try snapshot(id: "41-11-1-3333333333333333", source: "  my-agent  ")
        #expect(harness.source == "harness")
        #expect(claude.sourceName == "Claude Code")
        #expect(codex.sourceName == "Codex")
        #expect(custom.source == "  my-agent  ")
        #expect(custom.resolvedSource == "my-agent")
        #expect(custom.sourceName == "my-agent")
        // Unknown extra JSON keys alongside source remain tolerated (old/new reader compatibility).
        let raw = try JSONSerialization.data(withJSONObject: [
            "version": 2, "instance_id": "41-11-1-4444444444444444", "pid": 41,
            "process_start_sec": 11, "process_start_usec": 1, "revision": 1,
            "observed_uptime_ms": 10, "state": "ready", "source": "codex", "future_key": "ignored",
        ])
        let decoded = try JSONDecoder().decode(Snapshot.self, from: raw)
        #expect(decoded.source == "codex")
        #expect(decoded.sourceName == "Codex")
    }

    @Test func testMixedSourcePickerLabelsShowSourceWhenMultipleSourcesPresent() throws {
        let harness = try snapshot(id: "41-11-1-0123456789abcdef", source: "harness")
        let claude = try snapshot(id: "41-11-1-1111111111111111", source: "claude-code")
        let codex = try snapshot(id: "41-11-1-2222222222222222", source: "codex")
        let legacy = try snapshot(id: "42-11-1-3333333333333333", source: nil, pid: 42)
        #expect(SessionSource.hasMultipleSources(in: [harness, legacy]) == false)
        #expect(SessionSource.hasMultipleSources(in: [harness, claude, codex]) == true)

        let mixed = Snapshot.sessionPickerLabels(for: [harness, claude, codex])
        #expect(mixed[harness.id] == "Harness · Shared Project")
        #expect(mixed[claude.id] == "Claude Code · Shared Project")
        #expect(mixed[codex.id] == "Codex · Shared Project")
        #expect(Set(mixed.values).count == 3)

        // Single-source (including legacy nil + explicit harness) labels stay visually unchanged.
        let single = Snapshot.sessionPickerLabels(for: [harness, legacy])
        #expect(single[harness.id] == "Shared Project · 41")
        #expect(single[legacy.id] == "Shared Project · 42")
        #expect(!single.values.contains { $0.contains("Harness") })

        // Mixed sources with colliding labels still disambiguate deterministically.
        let otherClaude = try snapshot(id: "41-11-1-aaaaaaaaaaaaaaaa", source: "claude-code")
        let collided = Snapshot.sessionPickerLabels(for: [claude, otherClaude, harness])
        #expect(collided[claude.id] == "Claude Code · Shared Project · 11111111")
        #expect(collided[otherClaude.id] == "Claude Code · Shared Project · aaaaaaaa")
    }
}
