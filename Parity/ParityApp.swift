import AppKit
import Observation
import SwiftUI
import UserNotifications
import ParityCore

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var statusItem: NSStatusItem?
    private var statusDot: StatusDotView?
    private var lastIcon: AppModel.StatusIcon?
    private lazy var popover: NSPopover = makePopover()
    private var settingsWindow: NSWindow?
    private var missingWindow: NSWindow?
    private var trialSyncWindow: NSWindow?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Set before launch finishes so a click on a notification that launched Parity is delivered.
        UNUserNotificationCenter.current().delegate = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.onOpenSettings = { [weak self] in self?.openSettingsWindow() }
        model.onOpenMissingReview = { [weak self] in self?.openMissingWindow() }
        model.onOpenTrialSync = { [weak self] in self?.openTrialSyncWindow() }
        model.start()

        setupMainMenu()
        setupStatusItem()
        observeStatusSymbol()

        #if DEBUG
        // PARITY_SNAPSHOT=/path.png renders the menu panel offscreen after scanning (UI review without clicks).
        if let path = ProcessInfo.processInfo.environment["PARITY_SNAPSHOT"] {
            Task { @MainActor in
                let delay = ProcessInfo.processInfo.environment["PARITY_SNAPSHOT_DELAY"].flatMap(Double.init) ?? 8
                try? await Task.sleep(for: .seconds(delay))
                let view = MenuPanel(expanded: true)
                    .environment(model)
                    .background(Color(nsColor: .windowBackgroundColor))
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                renderer.proposedSize = ProposedViewSize(width: 360, height: 2400)
                if let cg = renderer.cgImage {
                    let rep = NSBitmapImageRep(cgImage: cg)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
            }
        }
        #endif
    }

    // MARK: Main Menu

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsAction), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit Parity", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func openSettingsAction() {
        openSettingsWindow()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let syncing = model.isSyncingBackups
        let cardBusy = model.cards.contains(where: \.isBusy)
        let recovering = model.isRecoveringBackupCaptures
        guard syncing || cardBusy || recovering else { return .terminateNow }

        let alert = NSAlert()
        if syncing {
            alert.messageText = "Backup in Progress"
            alert.informativeText = "Quitting now will pause the active backup transfer and save its checkpoint so large files resume next time Parity runs."
            alert.addButton(withTitle: "Keep Running")
            alert.addButton(withTitle: "Pause and Quit")
        } else {
            alert.messageText = "File Operation in Progress"
            alert.informativeText = "Parity is currently repairing, recovering, or clearing files. Wait for it to finish, or quit once the current file completes."
            alert.addButton(withTitle: "Keep Running")
            alert.addButton(withTitle: "Quit After Current File")
        }
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }

        if syncing { model.pauseBackupSync() }
        // Wait for background workers to flush checkpoints and finish atomic commits before exiting.
        Task { @MainActor in
            let deadline = Date().addingTimeInterval(15)
            while (model.isSyncingBackups || model.cards.contains(where: \.isBusy) || model.isRecoveringBackupCaptures),
                  Date() < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: Status Item & Popover

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            if let img = NSImage(named: "MenuBarIcon")?.copy() as? NSImage {
                img.size = NSSize(width: 18, height: 18)
                img.isTemplate = true
                button.image = img
            } else {
                let fallback = NSImage(systemSymbolName: "equal.circle", accessibilityDescription: "Parity")
                fallback?.isTemplate = true
                button.image = fallback
            }

            let dot = StatusDotView()
            dot.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(dot)
            NSLayoutConstraint.activate([
                dot.widthAnchor.constraint(equalToConstant: 6),
                dot.heightAnchor.constraint(equalToConstant: 6),
                dot.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -3),
                dot.bottomAnchor.constraint(equalTo: button.bottomAnchor, constant: -3),
            ])
            statusDot = dot
        }
        statusItem = item
        updateStatusIcon(model.statusIcon)
    }

    private func observeStatusSymbol() {
        withObservationTracking {
            _ = model.statusIcon
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateStatusIcon(self.model.statusIcon)
                self.observeStatusSymbol()
            }
        }
    }

    private func updateStatusIcon(_ icon: AppModel.StatusIcon) {
        guard icon != lastIcon, let button = statusItem?.button else { return }
        lastIcon = icon
        button.appearsDisabled = (icon == .idle)
        switch icon {
        case .idle, .active:
            statusDot?.color = nil
            button.setAccessibilityLabel("Parity")
        case .busy:
            statusDot?.color = .controlAccentColor
            button.setAccessibilityLabel("Parity — Working")
        case .warning:
            statusDot?.color = .systemOrange
            button.setAccessibilityLabel("Parity — Dropped Frames")
        case .alert:
            statusDot?.color = .systemRed
            if model.wrongSessionAlert != nil {
                button.setAccessibilityLabel("Parity — Backup Session Open in Capture One")
            } else if model.hasBackupOnlyCaptures {
                button.setAccessibilityLabel("Parity — Backup-Only Captures Detected")
            } else {
                button.setAccessibilityLabel("Parity — Incomplete Transfers")
            }
        }
    }

    private func makePopover() -> NSPopover {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        let hosting = NSHostingController(rootView: MenuPanel().environment(model))
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting
        return popover
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
        } else {
            showPopover()
        }
    }

    private func showPopover() {
        guard let button = statusItem?.button, !popover.isShown else {
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        if let view = popover.contentViewController?.view {
            view.layoutSubtreeIfNeeded()
            let size = view.fittingSize
            if size.width > 0, size.height > 0 {
                popover.contentSize = size
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    /// A click on a notification opens the menu panel; "Use as Backup…" goes straight to adding it.
    fileprivate func handleNotification(action: String, suggestionID: String?) {
        if action == Notifier.useAsBackupAction, let suggestionID {
            model.acceptBackupSuggestion(id: suggestionID)
        } else if action == UNNotificationDefaultActionIdentifier {
            showPopover()
        }
    }

    // MARK: Windows

    private func openSettingsWindow() {
        if popover.isShown { popover.performClose(nil) }

        if settingsWindow == nil {
            let tabs = SettingsTabViewController(model: model)
            let window = NSWindow(contentViewController: tabs)
            window.title = "General"
            window.styleMask = [.titled, .closable]
            window.toolbarStyle = .preference
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }

        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func openMissingWindow() {
        if popover.isShown { popover.performClose(nil) }

        if missingWindow == nil {
            let hosting = NSHostingController(
                rootView: MissingReviewView(onClose: { [weak self] in
                    self?.missingWindow?.close()
                })
                .environment(model)
            )
            let window = NSWindow(contentViewController: hosting)
            window.title = "Missing Frames"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 820, height: 600))
            window.minSize = NSSize(width: 580, height: 420)
            window.isReleasedWhenClosed = false
            window.center()
            missingWindow = window
        }

        NSApp.activate(ignoringOtherApps: true)
        missingWindow?.makeKeyAndOrderFront(nil)
    }

    private func openTrialSyncWindow() {
        if popover.isShown { popover.performClose(nil) }

        if trialSyncWindow == nil {
            let hosting = NSHostingController(
                rootView: TrialSyncView(onClose: { [weak self] in
                    self?.trialSyncWindow?.close()
                })
                .environment(model)
            )
            let window = NSWindow(contentViewController: hosting)
            window.title = "Trial Sync"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 920, height: 620))
            window.minSize = NSSize(width: 680, height: 440)
            window.isReleasedWhenClosed = false
            window.center()
            trialSyncWindow = window
        }

        NSApp.activate(ignoringOtherApps: true)
        trialSyncWindow?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
private final class SettingsTabViewController: NSTabViewController {
    private let model: AppModel

    init(model: AppModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
        tabStyle = .toolbar
        transitionOptions = []

        addTab(title: "General", symbol: "gearshape", view: GeneralSettingsView())
        addTab(title: "Backups", symbol: "externaldrive", view: BackupSettingsView())
        addTab(title: "Verification", symbol: "checkmark.shield", view: VerificationSettingsView())
        addTab(
            title: "Squawk",
            symbol: "iphone.radiowaves.left.and.right",
            view: SquawkSettingsView(onLayoutChange: { [weak self] in
                self?.scheduleResize()
            })
        )
        addTab(title: "Updates", symbol: "arrow.down.circle", view: UpdateSettingsView())
        addTab(
            title: "Advanced",
            symbol: "slider.horizontal.3",
            view: AdvancedSettingsView(onSectionChange: { [weak self] in
                self?.scheduleResize()
            })
        )
        addTab(title: "About", symbol: "info.circle", view: AboutSettingsView())
        observeDynamicLayout()
    }

    private func scheduleResize() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Wait one runloop turn so SwiftUI finishes updating the grouped Form's fittingSize.
            try? await Task.sleep(for: .milliseconds(30))
            if let item = self.tabViewItems[safe: self.selectedTabViewItemIndex] {
                self.resizeWindow(for: item, animated: true)
            }
        }
    }

    private func observeDynamicLayout() {
        withObservationTracking {
            _ = model.settings.projectRoots
            _ = model.settings.backupDestinations
            _ = model.settings.archiveRemovedBackupFiles
            _ = model.settings.squawkEnabled
            _ = model.companion.activeInvitation
            _ = model.companion.pairedDevices
            _ = model.c1Session
            _ = model.sessions
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.scheduleResize()
                self.observeDynamicLayout()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func addTab<V: View>(title: String, symbol: String, view: V) {
        let hosting = NSHostingController(rootView: view.environment(model))
        hosting.sizingOptions = .preferredContentSize
        // The tab controller owns the window title. Without these, every SwiftUI update pushes the
        // hosted view's (empty) title to the window, which flickers to "Untitled" on macOS 26.
        hosting.title = title
        hosting.sceneBridgingOptions = []
        let item = NSTabViewItem(viewController: hosting)
        item.label = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        addTabViewItem(item)
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        guard let tabViewItem else { return }
        view.window?.title = tabViewItem.label
        resizeWindow(for: tabViewItem)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if let item = tabViewItems[safe: selectedTabViewItemIndex] {
            view.window?.title = item.label
            resizeWindow(for: item, animated: false)
        }
    }

    private func resizeWindow(for item: NSTabViewItem, animated: Bool = true) {
        guard let window = view.window, let contentView = item.viewController?.view else { return }
        let targetSize = contentView.fittingSize
        guard targetSize.width > 0, targetSize.height > 0 else { return }
        let newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: targetSize))
        let topLeftY = window.frame.maxY
        let adjusted = NSRect(
            x: window.frame.origin.x,
            y: topLeftY - newFrame.height,
            width: newFrame.width,
            height: newFrame.height
        )
        // Grow at once: animating a taller window leaves the new content spilling past the bottom edge
        // until the animation catches up (the pairing code did this). Shrinking still animates, since
        // the content is already smaller and only empty space is left behind.
        let isGrowing = adjusted.height > window.frame.height + 0.5 || adjusted.width > window.frame.width + 0.5
        window.setFrame(adjusted, display: true, animate: animated && !isGrowing)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// Non-interactive colored status dot overlay for the menu bar icon (keeps the icon itself a pure template).
@MainActor
private final class StatusDotView: NSView {
    var color: NSColor? {
        didSet {
            isHidden = (color == nil)
            needsDisplay = true
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let color else { return }
        color.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    /// Shows banners even while Parity is the active app (its panel is open, say).
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let action = response.actionIdentifier
        let suggestionID = response.notification.request.content.userInfo[Notifier.suggestionIDKey] as? String
        await MainActor.run { handleNotification(action: action, suggestionID: suggestionID) }
    }
}
