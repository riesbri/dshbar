/// Synthetic states used by `--demo` and the shared ingestion path.
public enum DemoState: Hashable, Sendable {
    case none
    case run(RunState)
    case completion(CompletionKind)
    case compaction(CompactionKind)

    public var title: String {
        switch self {
        case .none: return "No session"
        case .run(let state): return state.label
        case .completion(let kind): return kind.label
        case .compaction(let kind): return kind.detail
        }
    }

    public func snapshot(now: UInt64) -> Snapshot? {
        switch self {
        case .none: return nil
        case .run(let state): return Snapshot.demo(state, now: now)
        case .completion(let kind): return Snapshot.demo(.ready, now: now, completion: kind)
        case .compaction(let kind): return Snapshot.demo(.ready, now: now, compactionOutcome: kind)
        }
    }

    public static let all: [DemoState] = {
        [.none] + RunState.allCases.map(DemoState.run) + CompletionKind.allCases.map(DemoState.completion)
            + CompactionKind.allCases.map(DemoState.compaction)
    }()
}
