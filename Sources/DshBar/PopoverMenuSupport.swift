import AppKit
import DshBarCore

/// Builds native AppKit menus with explicit enabled/checked state and closure-backed actions.
/// Each menu, including every submenu, disables automatic enabling so state is always explicit.
@MainActor
struct PopoverMenuBuilder {
    let menu: NSMenu

    init(title: String = "") {
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        self.menu = menu
    }

    init(menu: NSMenu) {
        menu.autoenablesItems = false
        self.menu = menu
    }

    func addSeparator() {
        guard !menu.items.isEmpty else { return }
        menu.addItem(.separator())
    }

    func addHeader(_ title: String) {
        menu.addItem(.sectionHeader(title: title))
    }

    @discardableResult
    func addItem(_ title: String,
                 checked: Bool = false,
                 enabled: Bool = true,
                 image: NSImage? = nil,
                 help: String? = nil,
                 action: @escaping () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(PopoverMenuActionTarget.invoke),
                              keyEquivalent: "")
        let target = PopoverMenuActionTarget(action)
        item.target = target
        item.representedObject = target
        item.state = checked ? .on : .off
        item.isEnabled = enabled
        if let image {
            item.image = image
            requestVisibleImage(for: item)
        }
        applyHelp(help, to: item)
        menu.addItem(item)
        return item
    }

    @discardableResult
    func addSubmenu(_ title: String,
                    help: String? = nil,
                    build: (PopoverMenuBuilder) -> Void) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        submenu.autoenablesItems = false
        parent.submenu = submenu
        parent.state = .off
        parent.isEnabled = true
        applyHelp(help, to: parent)
        build(PopoverMenuBuilder(menu: submenu))
        menu.addItem(parent)
        return parent
    }

    private func applyHelp(_ help: String?, to item: NSMenuItem) {
        guard let help, !help.isEmpty else { return }
        item.toolTip = help
        item.setAccessibilityHelp(help)
    }

    private func requestVisibleImage(for item: NSMenuItem) {
        // macOS 27 defaults to automatic image visibility; keep meaningful menu images visible.
#if compiler(>=6.4)
        if #available(macOS 27, *) {
            item.preferredImageVisibility = .visible
        }
#endif
    }
}

func popoverMenuSymbolImage(_ systemName: String) -> NSImage? {
    NSImage(systemSymbolName: systemName, accessibilityDescription: nil)
}

func popoverMenuColoredSymbolImage(_ systemName: String, color: NSColor) -> NSImage? {
    let configuration = NSImage.SymbolConfiguration(paletteColors: [color])
    return NSImage(systemSymbolName: systemName, accessibilityDescription: nil)?
        .withSymbolConfiguration(configuration)
}

/// Completion-first theme-colored dot paired with explicit state text in session menu rows.
func popoverMenuStateDot(for snapshot: Snapshot) -> NSImage? {
    let color: NSColor
    if let kind = snapshot.completion?.kind {
        color = completionColor(kind)
    } else {
        color = stateColor(snapshot.state)
    }
    return popoverMenuColoredSymbolImage("circle.fill", color: color)
}
