import AppKit
import DshBarCore

func accentNSColor(_ presentation: SessionPresentation?) -> NSColor {
    guard let presentation else { return .labelColor }
    if let kind = presentation.completionKind { return completionColor(kind) }
    return stateColor(presentation.state)
}

func completionColor(_ kind: CompletionKind) -> NSColor {
    switch kind {
    case .done: return .systemGreen
    case .interrupted: return .systemOrange
    case .error: return .systemRed
    case .limitReached: return .systemYellow
    case .blocked: return .systemPurple
    case .unknown: return .secondaryLabelColor
    }
}

func stateColor(_ state: RunState?) -> NSColor {
    switch state {
    case .waiting, .approval, .question: return .systemOrange
    case .thinking, .compacting: return .systemPurple
    case .generating: return .systemGreen
    case .tool: return .systemBlue
    case .offline: return .systemRed
    default: return .labelColor
    }
}

