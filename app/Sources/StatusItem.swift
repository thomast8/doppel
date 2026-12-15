import AppKit
import Combine
import SwiftUI

/// Where the menu bar panel goes: hanging just under the menu bar, its left
/// edge on the icon, and never past the screen's edges.
enum PanelPlacement {
    static let gap: CGFloat = 4
    static let margin: CGFloat = 8

    /// `fallbackX` is where the click happened. It is used when the icon is
    /// not on this screen, which is the case when a menu bar manager such as
    /// Thaw keeps the real icon pushed aside and shows a copy in its own bar.
    static func origin(itemFrame: CGRect?, fallbackX: CGFloat,
                       panelSize: CGSize, visibleFrame: CGRect) -> CGPoint {
        let preferredX: CGFloat
        if let itemFrame, visibleFrame.minX...visibleFrame.maxX ~= itemFrame.midX {
            preferredX = itemFrame.minX
        } else {
            preferredX = fallbackX - panelSize.width / 2
        }
        let lowest = visibleFrame.minX + margin
        let highest = max(lowest, visibleFrame.maxX - margin - panelSize.width)
        let x = min(max(preferredX, lowest), highest)
        let y = visibleFrame.maxY - gap - panelSize.height
        return CGPoint(x: x, y: y)
    }
}

/// Doppel's menu bar icon and its panel, built from AppKit pieces.
///
/// SwiftUI's window-style MenuBarExtra ignores an accessibility press on its
/// icon: the press succeeds but no panel opens. Menu bar managers such as Thaw
/// open a hidden app's icon with exactly that press, so Doppel never opened
/// from their bars. A plain status item button runs its action on a press like
/// on a click, and the panel here shows the same content.
@MainActor
final class StatusItemController: NSObject, NSWindowDelegate {
    private(set) static var shared: StatusItemController?

    private let store: InstanceStore
    private let statusItem: NSStatusItem
    private let panel: MenuPanel
    private var host: NSViewController?
    private var subscriptions = Set<AnyCancellable>()
    private var outsideClickMonitor: Any?
    private var lastClosed = Date.distantPast

    static func install(store: InstanceStore, updaterController: DoppelUpdater,
                        doppelUpdatesEnabled: Bool) {
        guard shared == nil else { return }
        shared = StatusItemController(
            store: store, updaterController: updaterController,
            doppelUpdatesEnabled: doppelUpdatesEnabled)
    }

    private init(store: InstanceStore, updaterController: DoppelUpdater,
                 doppelUpdatesEnabled: Bool) {
        self.store = store
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // The name the SwiftUI menu bar extra used, so macOS and menu bar
        // managers keep the icon where the user put it.
        statusItem.autosaveName = "Item"
        panel = MenuPanel()
        super.init()

        let content = MenuContent(
            store: store, updaterController: updaterController,
            doppelUpdatesEnabled: doppelUpdatesEnabled)
            .background(GlassBackground(cornerRadius: 12, fallbackMaterial: .popover))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        let host = NSHostingController(rootView: content)
        host.sizingOptions = [.preferredContentSize]
        panel.contentViewController = host
        self.host = host
        panel.delegate = self

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePanel(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            // The launch hooks need SwiftUI's openWindow, so they ride along in
            // a view that is always on screen: an empty one inside the button.
            let hooks = NSHostingView(rootView: LaunchHooks(store: store))
            hooks.frame = .zero
            button.addSubview(hooks)
        }

        store.$permissionStatuses
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshIcon() }
            .store(in: &subscriptions)
        refreshIcon()
    }

    private func refreshIcon() {
        guard let button = statusItem.button else { return }
        let healthy = store.permissionIssues.isEmpty
        button.image = healthy ? DoppelMenuBarMark.image : DoppelMenuBarMark.warningImage
        button.setAccessibilityLabel(
            healthy ? "Doppel" : "Doppel: managed app permissions need attention")
    }

    @objc private func togglePanel(_ sender: Any?) {
        if panel.isVisible {
            closePanel()
            return
        }
        // Clicking the icon while the panel is open first takes focus from the
        // panel, which closes it; that same click must not reopen it.
        guard Date().timeIntervalSince(lastClosed) > 0.25 else { return }
        showPanel()
    }

    private func showPanel() {
        let click = NSEvent.mouseLocation
        let itemFrame = statusItem.button?.window?.frame
        let screen = NSScreen.screens.first { $0.frame.contains(click) }
            ?? statusItem.button?.window?.screen ?? NSScreen.main
        guard let screen else { return }

        if let fitting = host?.view.fittingSize, fitting.width > 0, fitting.height > 0 {
            panel.setContentSize(fitting)
        }
        let size = panel.frame.size
        panel.setFrameOrigin(PanelPlacement.origin(
            itemFrame: itemFrame, fallbackX: click.x,
            panelSize: size, visibleFrame: screen.visibleFrame))
        statusItem.button?.highlight(true)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)

        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in self?.closePanel() }
        }
    }

    func closePanel() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
        statusItem.button?.highlight(false)
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        lastClosed = Date()
    }

    func windowDidResignKey(_ notification: Notification) {
        closePanel()
    }

    /// Content grows and shrinks (an update banner appears, instances are
    /// added); keep the panel's top edge pinned under the menu bar.
    func windowDidResize(_ notification: Notification) {
        guard panel.isVisible, let screen = panel.screen else { return }
        var frame = panel.frame
        frame.origin.y = screen.visibleFrame.maxY - PanelPlacement.gap - frame.height
        panel.setFrame(frame, display: true)
    }
}

/// A borderless panel that can take keyboard focus, as a menu bar panel does.
private final class MenuPanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 360, height: 400),
                   styleMask: [.borderless, .fullSizeContentView],
                   backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Escape closes the panel, as it closes a menu.
    override func cancelOperation(_ sender: Any?) {
        StatusItemController.shared?.closePanel()
    }
}

/// What used to hang off the MenuBarExtra label: opening the create window for
/// --show-create, and the setup guide the first time the instance list loads.
private struct LaunchHooks: View {
    @ObservedObject var store: InstanceStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                guard ProcessInfo.processInfo.arguments.contains("--show-create") else { return }
                openWindow(id: "create-instance")
                NSApp.activate(ignoringOtherApps: true)
            }
            .onChange(of: store.listLoaded) { _, loaded in
                let defaults = UserDefaults.standard
                guard SetupProgress.shouldAutoOpen(
                    listLoaded: loaded, instanceCount: store.instances.count,
                    alreadyShown: defaults.bool(forKey: SetupProgress.shownDefaultsKey)) else { return }
                defaults.set(true, forKey: SetupProgress.shownDefaultsKey)
                openWindow(id: "onboarding")
                NSApp.activate(ignoringOtherApps: true)
            }
    }
}
