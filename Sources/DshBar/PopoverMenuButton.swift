import AppKit
import SwiftUI

/// Shared compact button style for the popover footer and its direct actions.
struct CompactPopoverButtonStyle: ButtonStyle {
    var isActive: Bool = false

    func makeBody(configuration: Configuration) -> CompactPopoverButtonStyleBody {
        CompactPopoverButtonStyleBody(configuration: configuration, isActive: isActive)
    }
}

final class CompactPopoverButtonHoverState: ObservableObject {
    @Published var isHovering = false
}

struct CompactPopoverButtonStyleBody: View {
    let configuration: ButtonStyleConfiguration
    let isActive: Bool

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast
    @StateObject private var hover = CompactPopoverButtonHoverState()

    private var highlightOpacity: Double {
        let base: Double
        if configuration.isPressed {
            base = 0.18
        } else if isActive {
            base = 0.14
        } else if hover.isHovering && isEnabled {
            base = 0.07
        } else {
            base = 0
        }
        return contrast == .increased ? min(base * 1.5, 0.30) : base
    }

    var body: some View {
        configuration.label
            .font(.caption)
            .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 8)
            .frame(minHeight: 26)
            .background(GlassSurface(cornerRadius: GlassMetrics.controlRadius,
                                     highlight: highlightOpacity))
            .contentShape(RoundedRectangle(cornerRadius: GlassMetrics.controlRadius,
                                           style: .continuous))
            .onHover { hovering in
                hover.isHovering = hovering
            }
    }
}

/// Draws a visible keyboard focus ring around compact popover controls.
struct CompactPopoverFocusRing: ViewModifier {
    @FocusState private var isFocused: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .focusable(interactions: .activate)
            .focused($isFocused)
            .focusEffectDisabled()
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: GlassMetrics.controlRadius, style: .continuous)
                        .strokeBorder(Color.accentColor,
                                      lineWidth: contrast == .increased ? 3 : 2)
                        .allowsHitTesting(false)
                }
            }
    }
}

extension View {
    func compactPopoverFocusRing() -> some View {
        modifier(CompactPopoverFocusRing())
    }
}

/// Weak bridge between a SwiftUI menu trigger's background anchor view and its action.
final class PopoverMenuAnchorReference {
    weak var view: NSView?
}

private final class PopoverMenuAnchorView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }
}

private struct PopoverMenuAnchorRepresentable: NSViewRepresentable {
    let reference: PopoverMenuAnchorReference

    func makeNSView(context: Context) -> NSView {
        let view = PopoverMenuAnchorView()
        view.setAccessibilityElement(false)
        view.setAccessibilityHidden(true)
        reference.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // The weak anchor is stable across updates; do not publish or store state here.
    }
}

/// Small closure target retained by each menu item through `representedObject`.
final class PopoverMenuActionTarget: NSObject {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    @objc func invoke() {
        handler()
    }
}

/// Owns menu presentation for popover triggers. Menus are built lazily by the trigger action and
/// kept alive until tracking has finished and any dispatched selection action has run.
final class PopoverMenuPresenter {
    static let shared = PopoverMenuPresenter()

    private var activeMenus: [NSMenu] = []
    private var retiringMenus: [NSMenu] = []
    private var presentationGeneration: UInt64 = 0

    /// Reserves the current presentation generation so a deferred trigger cannot open after cancel.
    func beginPresentation() -> UInt64 {
        dispatchPrecondition(condition: .onQueue(.main))
        presentationGeneration &+= 1
        return presentationGeneration
    }

    func isCurrent(_ token: UInt64) -> Bool {
        token == presentationGeneration
    }

    func present(menu: NSMenu, at point: NSPoint, in view: NSView, token: UInt64,
                 onFinish: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard token == presentationGeneration else {
            onFinish()
            return
        }
        activeMenus.append(menu)
        _ = menu.popUp(positioning: nil, at: point, in: view)
        if let index = activeMenus.firstIndex(where: { $0 === menu }) {
            activeMenus.remove(at: index)
        }
        retiringMenus.append(menu)
        DispatchQueue.main.async { [weak self] in
            self?.retiringMenus.removeAll { $0 === menu }
        }
        onFinish()
    }

    /// Invalidates pending presentation and cancels any menu still tracking, for example when
    /// the popover closes underneath it.
    func cancelAll() {
        dispatchPrecondition(condition: .onQueue(.main))
        presentationGeneration &+= 1
        let menus = activeMenus
        for menu in menus {
            menu.cancelTracking()
        }
    }

    /// Lower leading edge of the trigger view in its own coordinates, flipped/RTL aware.
    static func anchorPoint(in view: NSView) -> NSPoint {
        let bounds = view.bounds
        let x = view.userInterfaceLayoutDirection == .rightToLeft ? bounds.maxX : bounds.minX
        let y = view.isFlipped ? bounds.maxY : bounds.minY
        return NSPoint(x: x, y: y)
    }
}

final class PopoverMenuButtonState: ObservableObject {
    let anchor = PopoverMenuAnchorReference()
    @Published var isPresenting = false
}

/// A real SwiftUI button that opens a freshly built native AppKit menu anchored to its bounds.
struct PopoverMenuButton<Label: View>: View {
    private let menu: () -> NSMenu
    private let label: () -> Label

    @StateObject private var state = PopoverMenuButtonState()

    init(menu: @escaping () -> NSMenu, @ViewBuilder label: @escaping () -> Label) {
        self.menu = menu
        self.label = label
    }

    var body: some View {
        Button(action: present) {
            label()
        }
        .buttonStyle(CompactPopoverButtonStyle(isActive: state.isPresenting))
        .compactPopoverFocusRing()
        .background(
            PopoverMenuAnchorRepresentable(reference: state.anchor)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        )
    }

    private func present() {
        let state = state
        guard !state.isPresenting else { return }
        state.isPresenting = true
        let token = PopoverMenuPresenter.shared.beginPresentation()
        let menu = menu
        // Let SwiftUI apply the active trigger fill before AppKit starts its tracking loop.
        DispatchQueue.main.async {
            guard PopoverMenuPresenter.shared.isCurrent(token),
                  let view = state.anchor.view, view.window != nil else {
                state.isPresenting = false
                return
            }
            let built = menu()
            guard !built.items.isEmpty else {
                state.isPresenting = false
                return
            }
            let point = PopoverMenuPresenter.anchorPoint(in: view)
            PopoverMenuPresenter.shared.present(menu: built, at: point, in: view, token: token) {
                state.isPresenting = false
            }
        }
    }
}
