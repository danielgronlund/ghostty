import Foundation
import Cocoa
import SwiftUI
import GhosttyKit

/// Controller for the "quick" terminal.
class QuickTerminalController: BaseTerminalController {
    override var windowNibName: NSNib.Name? { "QuickTerminal" }

    struct Tab: Identifiable {
        let id = UUID()
        var tree: SplitTree<Ghostty.SurfaceView>
        var focusedSurface: Ghostty.SurfaceView?
        var titleOverride: String?

        var titleSurface: Ghostty.SurfaceView? {
            if let focusedSurface, tree.contains(focusedSurface) { return focusedSurface }
            return tree.first
        }
    }

    /// Only the selected tab's tree is mounted in the panel. Other tabs keep
    /// their surface views and PTYs alive here while they are offscreen.
    @Published private(set) var tabs: [Tab] = []
    @Published private(set) var selectedTabID: Tab.ID?
    private var selectedTabIndex: Int? { tabs.firstIndex { $0.id == selectedTabID } }
    private var switchingTabs = false
    private var initialSurfaceConfig: Ghostty.SurfaceConfiguration?

    var hasMultipleTabs: Bool { tabs.count > 1 }

    /// Match the regular title bar by using the pane that meets the tab bar.
    var tabBarSurface: Ghostty.SurfaceView? {
        guard let root = surfaceTree.zoomed ?? surfaceTree.root else { return nil }
        if let focusedSurface, let node = root.node(view: focusedSurface),
           root.spatial().doesBorder(side: .up, from: node) {
            return focusedSurface
        }

        return root.leftmostLeaf()
    }

    /// The position for the quick terminal.
    let position: QuickTerminalPosition

    /// The current state of the quick terminal
    private(set) var visible: Bool = false

    /// The previously running application when the terminal is shown. This is NEVER Ghostty.
    /// If this is set then when the quick terminal is animated out then we will restore this
    /// application to the front.
    private var previousApp: NSRunningApplication?

    // The active space when the quick terminal was last shown.
    private var previousActiveSpace: CGSSpace?

    private var pendingFocusLoss: DispatchWorkItem?
    private var activatingApplication: NSRunningApplication?

    /// Cache for per-screen window state.
    let screenStateCache: QuickTerminalScreenStateCache

    /// Non-nil if we have hidden dock state.
    private var hiddenDock: HiddenDock?

    /// The configuration derived from the Ghostty config so we don't need to rely on references.
    private var derivedConfig: DerivedConfig

    /// Tracks if we're currently handling a manual resize to prevent recursion
    private var isHandlingResize: Bool = false

    /// This is set to false by init if the window managed by this controller should not be restorable.
    /// For example, terminals executing custom scripts are not restorable.
    let restorable: Bool
    private(set) var pendingRestorationState: QuickTerminalRestorableState?

    init(_ ghostty: Ghostty.App,
         position: QuickTerminalPosition = .top,
         baseConfig base: Ghostty.SurfaceConfiguration? = nil,
         restorationState: QuickTerminalRestorableState? = nil,
    ) {
        self.position = position
        self.derivedConfig = DerivedConfig(ghostty.config)
        // The window we manage is not restorable if we've specified a command
        // to execute. We do this because the restored window is meaningless at the
        // time of writing this: it'd just restore to a shell in the same directory
        // as the script. We may want to revisit this behavior when we have scrollback
        // restoration.
        restorable = (base?.command ?? "") == ""
        self.pendingRestorationState = restorationState
        self.initialSurfaceConfig = base
        self.screenStateCache = QuickTerminalScreenStateCache(stateByDisplay: restorationState?.screenStateEntries ?? [:])
        // Important detail here: we initialize with an empty surface tree so
        // that we don't start a terminal process. This gets started when the
        // first terminal is shown in `animateIn`.
        super.init(ghostty, baseConfig: base, surfaceTree: .init())

        // Setup our notifications for behaviors
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(applicationWillTerminate(_:)),
            name: NSApplication.willTerminateNotification,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(onToggleFullscreen(notification:)),
            name: Ghostty.Notification.ghosttyToggleFullscreen,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(ghosttyConfigDidChange(_:)),
            name: .ghosttyConfigDidChange,
            object: nil)
        center.addObserver(
            self,
            selector: #selector(onCloseWindow(_:)),
            name: .ghosttyCloseWindow,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(onNewTab),
            name: Ghostty.Notification.ghosttyNewTab,
            object: nil)
        for name in [
            Ghostty.Notification.ghosttyGotoTab,
            .ghosttyMoveTab,
            .ghosttyCloseTab,
            .ghosttyCloseOtherTabs,
            .ghosttyCloseTabsOnTheRight,
        ] {
            center.addObserver(self, selector: #selector(onTabAction(_:)), name: name, object: nil)
        }
        center.addObserver(
            self,
            selector: #selector(windowDidResize(_:)),
            name: NSWindow.didResizeNotification,
            object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(workspaceDidActivateApplication(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported for this view")
    }

    deinit {
        // Remove all of our notificationcenter subscriptions
        let center = NotificationCenter.default
        center.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        pendingFocusLoss?.cancel()

        // Make sure we restore our hidden dock
        hiddenDock = nil
    }

    // MARK: NSWindowController

    override func windowDidLoad() {
        super.windowDidLoad()
        guard let window = self.window else { return }

        // The controller is the window delegate so we can detect events such as
        // window close so we can animate out.
        window.delegate = self

        // The quick window is restored by `screenStateCache`.
        // We disable this for better control
        window.isRestorable = false

        // Setup our configured appearance that we support.
        syncAppearance()

        // Setup our initial size based on our configured position
        position.setLoaded(window, size: derivedConfig.quickTerminalSize)

        // Upon first adding this Window to its host view, older SwiftUI
        // seems to have a "hiccup" and corrupts the frameRect,
        // sometimes setting the size to zero, sometimes corrupting it.
        // We pass the actual window's frame as "initial" frame directly
        // to the window, so it can use that instead of the frameworks
        // "interpretation"
        if let qtWindow = window as? QuickTerminalWindow {
            qtWindow.initialFrame = window.frame
        }

        // Setup our content
        window.contentView = TerminalViewContainer {
            VStack(spacing: 0) {
                QuickTerminalTabBar(controller: self)
                TerminalView(ghostty: ghostty, viewModel: self, delegate: self)
            }
        }

        // Clear out our frame at this point, the fixup from above is complete.
        if let qtWindow = window as? QuickTerminalWindow {
            qtWindow.initialFrame = nil
        }

        // Animate the window in
        animateIn()
    }

    // MARK: NSWindowDelegate

    override func windowDidBecomeKey(_ notification: Notification) {
        super.windowDidBecomeKey(notification)

        // If we're not visible we don't care to run the logic below. It only
        // applies if we can be seen.
        guard visible else { return }

        // Re-hide the dock if we were hiding it before.
        hiddenDock?.hide()
    }

    override func windowDidResignKey(_ notification: Notification) {
        super.windowDidResignKey(notification)
        scheduleFocusLossCheck()
    }

    @objc private func workspaceDidActivateApplication(_ notification: Notification) {
        guard visible,
              let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        activatingApplication = app
        scheduleFocusLossCheck()
    }

    private func scheduleFocusLossCheck() {
        guard visible, pendingFocusLoss == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.checkForFocusLoss() }
        pendingFocusLoss = work

        // Window focus and the active Space can change in either order. Give
        // AppKit and the workspace a chance to settle before deciding to hide.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50), execute: work)
    }

    private func checkForFocusLoss() {
        pendingFocusLoss = nil
        let activatingApplication = self.activatingApplication
        self.activatingApplication = nil

        guard visible, let window, window.attachedSheet == nil else { return }

        // A nonactivating panel can remain key in AppKit after another app
        // takes over. A new foreground app is evidence of focus loss even
        // if AppKit didn't deliver windowDidResignKey.
        let otherAppActivated = activatingApplication.map {
            $0.processIdentifier == NSWorkspace.shared.frontmostApplication?.processIdentifier
        } ?? false
        guard !window.isKeyWindow || otherAppActivated else { return }

        if NSApp.isFrontmost { previousApp = nil }
        hiddenDock?.restore()
        guard derivedConfig.quickTerminalAutoHide else { return }

        let space = CGSSpace.active()
        guard !otherAppActivated,
              derivedConfig.quickTerminalSpaceBehavior == .move,
              previousActiveSpace != space else {
            animateOut()
            return
        }

        // A Space change by itself can move the panel. An explicit handoff to
        // another app is handled above, even if it also changed Spaces.
        previousActiveSpace = space
        if let fullscreenStyle, fullscreenStyle.isFullscreen {
            fullscreenStyle.exit()
            DispatchQueue.main.async { [weak self] in
                guard let self, visible, previousActiveSpace == space else { return }
                onToggleFullscreen()
            }
        }
        makeWindowKey(window, retries: 10)
    }

    override func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window == self.window,
              visible,
              !isHandlingResize else { return }
        guard let screen = window.screen ?? NSScreen.main else { return }

        // Prevent recursive loops
        isHandlingResize = true
        defer { isHandlingResize = false }

        switch position {
        case .top, .bottom, .center:
            // For centered positions (top, bottom, center), we need to recenter the window
            // when it's manually resized to maintain proper positioning
            let newOrigin = position.centeredOrigin(for: window, on: screen)
            window.setFrameOrigin(newOrigin)
        case .left, .right:
            // For side positions, we may need to adjust vertical centering
            let newOrigin = position.verticallyCenteredOrigin(for: window, on: screen)
            window.setFrameOrigin(newOrigin)
        }
    }

    // MARK: Base Controller Overrides

    override var surfaces: [Ghostty.SurfaceView] { tabs.flatMap { Array($0.tree) } }

    override func ownsSurface(_ surface: Ghostty.SurfaceView) -> Bool {
        tabs.contains { $0.tree.contains(surface) }
    }

    override func focusSurface(_ view: Ghostty.SurfaceView) {
        guard let tab = tabs.first(where: { $0.tree.contains(view) }) else { return }
        selectTab(tab.id, focus: view)
        if visible {
            super.focusSurface(view)
        } else {
            animateIn()
        }
    }

    func setTabTitle(_ title: String?, containing surface: Ghostty.SurfaceView) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.tree.contains(surface) }) else { return false }
        if tabs[index].id == selectedTabID {
            titleOverride = title
        } else {
            tabs[index].titleOverride = title
        }
        return true
    }

    override func focusedSurfaceDidChange(to view: Ghostty.SurfaceView?) {
        guard let view, surfaceTree.contains(view) else { return }
        super.focusedSurfaceDidChange(to: view)
        if let index = selectedTabIndex, tabs[index].focusedSurface != view {
            tabs[index].focusedSurface = view
        }
    }

    override var titleOverride: String? {
        didSet {
            if let index = selectedTabIndex, tabs[index].titleOverride != titleOverride {
                tabs[index].titleOverride = titleOverride
            }
        }
    }

    override func surfaceTreeDidChange(from: SplitTree<Ghostty.SurfaceView>, to: SplitTree<Ghostty.SurfaceView>) {
        super.surfaceTreeDidChange(from: from, to: to)
        updateColorSchemeForSurfaceTree(force: true)
        guard !switchingTabs, let index = selectedTabIndex else { return }

        if to.isEmpty {
            removeTabs([tabs[index].id])
        } else {
            tabs[index].tree = to
            if !visible { animateIn() }
        }
    }

    override func surfaceTreeUndoContext(removesTree: Bool) -> (BaseTerminalController) -> Bool {
        guard let index = selectedTabIndex else { return { _ in false } }
        let id = tabs[index].id
        // Moving the last split to another window removes its original tab.
        let removedTab = removesTree ? tabs[index] : nil
        return { controller in
            guard let controller = controller as? QuickTerminalController else { return false }
            if !controller.tabs.contains(where: { $0.id == id }) {
                guard let removedTab else { return false }
                controller.tabs.insert(removedTab, at: min(index, controller.tabs.count))
            }
            controller.selectTab(id)
            return true
        }
    }

    override func closeSurface(_ view: Ghostty.SurfaceView, withConfirmation: Bool = true) {
        guard !surfaceTree.contains(view) else {
            super.closeSurface(view, withConfirmation: withConfirmation)
            return
        }
        guard let tab = tabs.first(where: { $0.tree.contains(view) }) else { return }
        if withConfirmation && !view.processExited {
            focusSurface(view)
            super.closeSurface(view, withConfirmation: withConfirmation)
        } else if let index = tabs.firstIndex(where: { $0.id == tab.id }),
                  let node = tab.tree.root?.node(view: view) {
            let tree = tab.tree.removing(node)
            if tree.isEmpty {
                removeTabs([tab.id])
            } else {
                tabs[index].tree = tree
                tabs[index].focusedSurface = tabs[index].titleSurface
            }
        }
    }

    override func closeSurface(
        _ node: SplitTree<Ghostty.SurfaceView>.Node,
        withConfirmation: Bool = true
    ) {
        guard surfaceTree.root == node, case .leaf(let surface) = node else {
            super.closeSurface(node, withConfirmation: withConfirmation)
            return
        }
        guard let id = selectedTabID else { return }
        if surface.processExited {
            removeTabs([id])
        } else if !hasMultipleTabs {
            animateOut()
        } else if withConfirmation {
            requestCloseTabs([id])
        } else {
            closeTabs([id])
        }
    }

    override func newSplit(
        at oldView: Ghostty.SurfaceView,
        direction: SplitTree<Ghostty.SurfaceView>.NewDirection,
        baseConfig config: Ghostty.SurfaceConfiguration? = nil
    ) -> Ghostty.SurfaceView? {
        guard let tab = tabs.first(where: { $0.tree.contains(oldView) }) else { return nil }
        if tab.id != selectedTabID { selectTab(tab.id, focus: oldView) }
        var config = config ?? Ghostty.SurfaceConfiguration()
        config.environmentVariables["GHOSTTY_QUICK_TERMINAL"] = "1"
        return super.newSplit(at: oldView, direction: direction, baseConfig: config)
    }

    // MARK: Methods

    func toggle() {
        if visible {
            animateOut()
        } else {
            animateIn()
        }
    }

    func animateIn() {
        guard let window = self.window else { return }

        // Set our visibility state
        guard !visible else { return }
        visible = true

        // Notify the change
        NotificationCenter.default.post(
            name: .quickTerminalDidChangeVisibility,
            object: self
        )

        // If we have a previously focused application and it isn't us, then
        // we want to store it so we can restore state later.
        if !NSApp.isActive {
            if let previousApp = NSWorkspace.shared.frontmostApplication,
               previousApp.bundleIdentifier != Bundle.main.bundleIdentifier {
                self.previousApp = previousApp
            }
        }

        // Set previous active space
        self.previousActiveSpace = CGSSpace.active()

        if tabs.isEmpty {
            if let restorationState = pendingRestorationState {
                tabs = restorationState.tabs.compactMap { state in
                    guard !state.tree.isEmpty else { return nil }
                    return Tab(
                        tree: state.tree,
                        focusedSurface: state.tree.first { $0.id.uuidString == state.focusedSurface },
                        titleOverride: state.titleOverride)
                }
                if !tabs.isEmpty {
                    selectTab(tabs[min(max(0, restorationState.selectedIndex), tabs.count - 1)].id)
                }
            }
            if tabs.isEmpty {
                insertTab(config: initialSurfaceConfig)
            }
        }
        initialSurfaceConfig = nil

        // Animate the window in
        animateWindowIn(window: window, from: position)
        // Clear the restoration state after first use
        pendingRestorationState = nil
    }

    func animateOut() {
        guard let window = self.window else { return }

        // Set our visibility state
        guard visible else { return }
        visible = false
        pendingFocusLoss?.cancel()
        pendingFocusLoss = nil
        activatingApplication = nil

        // Notify the change
        NotificationCenter.default.post(
            name: .quickTerminalDidChangeVisibility,
            object: self
        )

        animateWindowOut(window: window, to: position)
    }

    func saveScreenState(exitFullscreen: Bool) {
        guard visible else { return }
        saveVisibleScreenState(exitFullscreen: exitFullscreen)
    }

    private func saveVisibleScreenState(exitFullscreen: Bool) {
        // Exit fullscreen before reading the frame. When hidden, keep the frame
        // we cached before the hide animation moved the panel offscreen.
        if exitFullscreen, let fullscreenStyle, fullscreenStyle.isFullscreen {
            fullscreenStyle.exit()
        }
        guard let window else { return }
        // Save the current window frame before animating out. This preserves
        // the user's preferred window size and position for when the quick
        // terminal is reactivated with a new surface. Without this, SwiftUI
        // would reset the window to its minimum content size.
        if window.frame.width > 0 && window.frame.height > 0, let screen = window.screen {
            screenStateCache.save(frame: window.frame, for: screen)
        }
    }

    private func animateWindowIn(window: NSWindow, from position: QuickTerminalPosition) {
        guard let screen = derivedConfig.quickTerminalScreen.screen else { return }

        // Grab our last closed frame to use from the cache.
        let closedFrame = screenStateCache.frame(for: screen)

        // Move our window off screen to the initial animation position.
        position.setInitial(
            in: window,
            on: screen,
            terminalSize: derivedConfig.quickTerminalSize,
            closedFrame: closedFrame)

        // We need to set our window level to a high value. In testing, only
        // popUpMenu and above do what we want. This gets it above the menu bar
        // and lets us render off screen.
        window.level = .popUpMenu

        // Order the panel in for animation and focus its pane as soon as the
        // view hierarchy is ready. Don't make an empty panel key.
        DispatchQueue.main.async {
            guard self.visible else { return }
            window.orderFront(nil)
            self.makeWindowKey(window)
        }

        // If our dock position would conflict with our target location then
        // we autohide the dock.
        if position.conflictsWithDock(on: screen) {
            if hiddenDock == nil {
                hiddenDock = .init()
            }

            hiddenDock?.hide()
        } else {
            // Ensure we don't have any hidden dock if we don't conflict.
            // The deinit will restore.
            hiddenDock = nil
        }

        // Run the animation that moves our window into the proper place and makes
        // it visible.
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = derivedConfig.quickTerminalAnimationDuration
            context.timingFunction = .init(name: .easeIn)
            position.setFinal(
                in: window.animator(),
                on: screen,
                terminalSize: derivedConfig.quickTerminalSize,
                closedFrame: closedFrame)
        }, completionHandler: {
            // There is a very minor delay here so waiting at least an event loop tick
            // keeps us safe from the view not being on the window.
            DispatchQueue.main.async {
                // If we canceled our animation clean up some state.
                guard self.visible else {
                    self.hiddenDock = nil
                    return
                }

                // After animating in, we reset the window level to a value that
                // is above other windows but not as high as popUpMenu. This allows
                // things like IME dropdowns to appear properly.
                window.level = .floating

                // Now that the window is visible, sync our appearance. This function
                // requires the window is visible.
                self.syncAppearance()

                // On an ordinary desktop, keep the app activation that brings
                // our menus forward. In a fullscreen Space, take keyboard focus
                // through the panel so activation doesn't switch Spaces.
                guard self.pendingFocusLoss == nil else { return }
                if !NSApp.isActive, CGSSpace.active().type != .fullscreen {
                    self.makeWindowKey(window)
                    NSApp.activate(ignoringOtherApps: true)
                    DispatchQueue.main.async {
                        self.makeWindowKey(window, retries: 10)
                    }
                } else {
                    self.makeWindowKey(window, retries: 10)
                }
            }
        })
    }

    /// Attempt to make a window key, supporting retries if necessary. The retries will be attempted
    /// on a separate event loop tick.
    ///
    /// The window must contain the focused surface for this terminal controller.
    private func makeWindowKey(_ window: NSWindow, retries: UInt8 = 0) {
        guard visible, pendingFocusLoss == nil else { return }

        // Install the pane as first responder before asking the panel to take
        // keyboard focus. SwiftUI may not have attached the selected pane yet.
        if let focusedSurface, focusedSurface.window == window {
            if window.firstResponder !== focusedSurface {
                window.makeFirstResponder(focusedSurface)
            }
            if !window.isKeyWindow {
                window.makeKeyAndOrderFront(nil)
            }
            if window.isKeyWindow, window.firstResponder === focusedSurface { return }
        }

        guard retries > 0 else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(25)) {
            self.makeWindowKey(window, retries: retries - 1)
        }
    }

    private func animateWindowOut(window: NSWindow, to position: QuickTerminalPosition) {
        saveVisibleScreenState(exitFullscreen: true)

        // If we hid the dock then we unhide it.
        hiddenDock = nil

        // If the window isn't on our active space then we don't animate, we just
        // hide it.
        if !window.isOnActiveSpace {
            self.previousApp = nil
            window.orderOut(self)
            // If our application is hidden previously, we hide it again
            if (NSApp.delegate as? AppDelegate)?.hiddenState != nil {
                NSApp.hide(nil)
            }
            return
        }

        // We always animate out to whatever screen the window is actually on.
        guard let screen = window.screen ?? NSScreen.main else { return }

        // If we have a previously active application, restore focus to it. We
        // do this BEFORE the animation below because when the animation completes
        // macOS will bring forward another window.
        if let previousApp = self.previousApp {
            // Make sure we unset the state no matter what
            self.previousApp = nil

            if NSApp.isFrontmost && !previousApp.isTerminated {
                // A nonactivating panel can leave another app frontmost. Let it
                // keep focus, especially when clicking away from Quick Terminal.
                _ = previousApp.activate(options: [])
            }
        }

        // We need to set our window level to a high value. In testing, only
        // popUpMenu and above do what we want. This gets it above the menu bar
        // and lets us render off screen.
        window.level = .popUpMenu

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = derivedConfig.quickTerminalAnimationDuration
            context.timingFunction = .init(name: .easeIn)
            position.setInitial(
                in: window.animator(),
                on: screen,
                terminalSize: derivedConfig.quickTerminalSize,
                closedFrame: window.frame)
        }, completionHandler: {
            // This causes the window to be removed from the screen list and macOS
            // handles what should be focused next.
            guard !self.visible else { return }
            window.orderOut(self)
            // If our application is hidden previously, we hide it again
            if (NSApp.delegate as? AppDelegate)?.hiddenState != nil {
                NSApp.hide(nil)
            }
        })
    }

    override func syncAppearance() {
        guard let window else { return }

        defer { updateColorSchemeForSurfaceTree() }
        // Change the collection behavior of the window depending on the configuration.
        let collectionBehavior = derivedConfig.quickTerminalSpaceBehavior.collectionBehavior
        if window.collectionBehavior != collectionBehavior {
            window.collectionBehavior = collectionBehavior
        }

        // If our window is not visible, then no need to sync the appearance yet.
        // Some APIs such as window blur have no effect unless the window is visible.
        guard window.isVisible else { return }

        // If we have window transparency then set it transparent. Otherwise set it opaque.
        // Also check if the user has overridden transparency to be fully opaque.
        if !isBackgroundOpaque && (self.derivedConfig.backgroundOpacity < 1 || derivedConfig.backgroundBlur.isGlassStyle) {
            window.isOpaque = false

            // This is weird, but we don't use ".clear" because this creates a look that
            // matches Terminal.app much more closer. This lets users transition from
            // Terminal.app more easily.
            window.backgroundColor = .white.withAlphaComponent(0.001)

            if !derivedConfig.backgroundBlur.isGlassStyle, let app = ghostty.app {
                ghostty_set_window_background_blur(app, Unmanaged.passUnretained(window).toOpaque())
            }
        } else {
            window.isOpaque = true
            window.backgroundColor = .windowBackgroundColor
        }

        terminalViewContainer?.ghosttyConfigDidChange(ghostty.config, preferredBackgroundColor: nil)
    }

    override func confirmCloseAsync(messageText: String, informativeText: String, confirmButtonTitle: String = "Close") async -> NSApplication.ModalResponse? {

        let waitTime = visible ? 0 : 0.25
        animateIn()

        try? await Task.sleep(for: .seconds(waitTime))

        return await super.confirmCloseAsync(messageText: messageText, informativeText: informativeText, confirmButtonTitle: confirmButtonTitle)
    }

    // MARK: First Responder

    @IBAction override func closeWindow(_ sender: Any) {
        animateOut()
    }

    @IBAction func newTab(_ sender: Any?) {
        if let surface = focusedSurface?.surface {
            ghostty.newTab(surface: surface)
        } else {
            createTab(config: nil)
        }
    }

    @IBAction func closeTab(_ sender: Any?) {
        guard let id = selectedTabID else { return }
        requestCloseTabs([id], hideLastTab: true)
    }

    @IBAction func toggleGhosttyFullScreen(_ sender: Any) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.toggleFullscreen(surface: surface)
    }

    @IBAction func toggleTerminalInspector(_ sender: Any?) {
        guard let surface = focusedSurface?.surface else { return }
        ghostty.toggleTerminalInspector(surface: surface)
    }

    // MARK: Notifications

    @objc private func applicationWillTerminate(_ notification: Notification) {
        // If the application is going to terminate we want to make sure we
        // restore any global dock state. I think deinit should be called which
        // would call this anyways but I can't be sure so I will do this too.
        hiddenDock = nil
    }

    @objc private func onToggleFullscreen(notification: SwiftUI.Notification) {
        guard let target = notification.object as? Ghostty.SurfaceView else { return }
        guard target == self.focusedSurface else { return }
        onToggleFullscreen()
    }

    private func onToggleFullscreen() {
        // We ignore the configured fullscreen style and always use non-native
        // because the way the quick terminal works doesn't support native.
        let mode: FullscreenMode
        if NSApp.isFrontmost {
            // If we're frontmost and we have a notch then we keep padding
            // so all lines of the terminal are visible.
            if window?.screen?.hasNotch ?? false {
                mode = .nonNativePaddedNotch
            } else {
                mode = .nonNative
            }
        } else {
            // An additional detail is that if the is NOT frontmost, then our
            // NSApp.presentationOptions will not take effect so we must always
            // do the visible menu mode since we can't get rid of the menu.
            mode = .nonNativeVisibleMenu
        }

        toggleFullscreen(mode: mode)
    }

    @objc private func ghosttyConfigDidChange(_ notification: Notification) {
        // We only care if the configuration is a global configuration, not a
        // surface-specific one.
        guard notification.object == nil else { return }

        // Get our managed configuration object out
        guard let config = notification.userInfo?[
            Notification.Name.GhosttyConfigChangeKey
        ] as? Ghostty.Config else { return }

        // Update our derived config
        self.derivedConfig = DerivedConfig(config)

        syncAppearance()

        terminalViewContainer?.ghosttyConfigDidChange(config, preferredBackgroundColor: nil)
    }

    @objc private func onCloseWindow(_ notification: Notification) {
        guard let surface = notification.object as? Ghostty.SurfaceView, ownsSurface(surface) else { return }
        animateOut()
    }

    @objc private func onNewTab(notification: Notification) {
        guard let surface = notification.object as? Ghostty.SurfaceView, ownsSurface(surface) else { return }
        createTab(
            config: notification.userInfo?[Ghostty.Notification.NewSurfaceConfigKey] as? Ghostty.SurfaceConfiguration,
            after: surface)
    }

    @objc private func onTabAction(_ notification: Notification) {
        guard let surface = notification.object as? Ghostty.SurfaceView,
              let index = tabs.firstIndex(where: { $0.tree.contains(surface) }) else { return }

        switch notification.name {
        case Ghostty.Notification.ghosttyGotoTab:
            guard let action = notification.userInfo?[Ghostty.Notification.GotoTabKey] as? ghostty_action_goto_tab_e else {
                return
            }
            let destination: Int
            switch action {
            case GHOSTTY_GOTO_TAB_PREVIOUS: destination = (index + tabs.count - 1) % tabs.count
            case GHOSTTY_GOTO_TAB_NEXT: destination = (index + 1) % tabs.count
            case GHOSTTY_GOTO_TAB_LAST: destination = tabs.count - 1
            default:
                guard action.rawValue > 0 else { return }
                destination = min(Int(action.rawValue) - 1, tabs.count - 1)
            }
            selectTab(tabs[destination].id)

        case .ghosttyMoveTab:
            guard let action = notification.userInfo?[Notification.Name.GhosttyMoveTabKey] as? Ghostty.Action.MoveTab else {
                return
            }
            let amount = min(max(-index, action.amount), tabs.count - 1 - index)
            moveTab(from: index, to: index + amount)

        case .ghosttyCloseTab:
            requestCloseTabs([tabs[index].id], hideLastTab: true)

        case .ghosttyCloseOtherTabs:
            requestCloseTabs(Set(tabs.map(\.id)).subtracting([tabs[index].id]))

        case .ghosttyCloseTabsOnTheRight:
            requestCloseTabs(Set(tabs.dropFirst(index + 1).map(\.id)))

        default:
            break
        }
    }

    // MARK: Tabs

    @discardableResult
    func createTab(
        config: Ghostty.SurfaceConfiguration?,
        after parent: Ghostty.SurfaceView? = nil
    ) -> Ghostty.SurfaceView? {
        let tabID = parent.flatMap { view in tabs.first { $0.tree.contains(view) }?.id }
        guard let tab = insertTab(config: config, after: tabID) else { return nil }
        registerUndoForOpeningTabs([tab.id], action: "New Tab")
        animateIn()
        return tab.focusedSurface
    }

    @discardableResult
    private func insertTab(config: Ghostty.SurfaceConfiguration?, after tabID: Tab.ID? = nil) -> Tab? {
        guard let app = ghostty.app else { return nil }
        var config = config ?? Ghostty.SurfaceConfiguration()
        config.environmentVariables["GHOSTTY_QUICK_TERMINAL"] = "1"
        let view = Ghostty.SurfaceView(app, baseConfig: config)
        let tab = Tab(tree: SplitTree(view: view), focusedSurface: view)
        let parentIndex = tabs.firstIndex { $0.id == tabID } ?? selectedTabIndex
        let index = ghostty.config.windowNewTabPosition == "end" ? tabs.count : (parentIndex ?? -1) + 1
        tabs.insert(tab, at: index)
        selectTab(tab.id)
        return tab
    }

    func selectTab(_ id: Tab.ID, focus: Ghostty.SurfaceView? = nil) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        if id != selectedTabID {
            commandPaletteIsShowing = false
            if let index = selectedTabIndex, let focusedSurface, surfaceTree.contains(focusedSurface) {
                tabs[index].focusedSurface = focusedSurface
            }
            deactivateCurrentTab()

            switchingTabs = true
            selectedTabID = id
            surfaceTree = tab.tree
            titleOverride = tab.titleOverride
            switchingTabs = false
        }

        guard let view = focus ?? tab.titleSurface else { return }
        focusedSurfaceDidChange(to: view)
        if visible { Ghostty.moveFocus(to: view) }
    }

    private func deactivateCurrentTab() {
        for view in surfaceTree {
            view.focusDidChange(false)
            if let surface = view.surface, view.isWindowVisible {
                ghostty_surface_set_occlusion(surface, false)
                view.isWindowVisible = false
            }
        }
    }

    func requestCloseTabs(_ ids: Set<Tab.ID>, hideLastTab: Bool = false) {
        guard !ids.isEmpty, window?.attachedSheet == nil else { return }
        if hideLastTab && tabs.count == 1 {
            animateOut()
            return
        }

        guard tabs.contains(where: { ids.contains($0.id) && $0.tree.contains(where: { $0.needsConfirmQuit }) }) else {
            closeTabs(ids)
            return
        }

        Task {
            let response = await confirmCloseAsync(
                messageText: "Close Terminal Tabs?",
                informativeText: "Closing these tabs will kill their running processes.")
            guard response == .alertFirstButtonReturn || response == .OK else { return }
            closeTabs(ids)
        }
    }

    private func closeTabs(_ ids: Set<Tab.ID>, action: String? = nil) {
        let closed = tabs.enumerated().filter { ids.contains($0.element.id) }
        guard !closed.isEmpty else { return }
        let selection = selectedTabID
        let action = action ?? (closed.count == 1 ? "Close Tab" : "Close Tabs")
        removeTabs(ids)

        undoManager?.setActionName(action)
        undoManager?.registerUndo(withTarget: self, expiresAfter: undoExpiration) { target in
            for (index, tab) in closed {
                target.tabs.insert(tab, at: min(index, target.tabs.count))
            }
            if let selection { target.selectTab(selection) }
            target.animateIn()
            target.registerUndoForOpeningTabs(ids, action: action)
        }
    }

    private func registerUndoForOpeningTabs(_ ids: Set<Tab.ID>, action: String) {
        undoManager?.setActionName(action)
        undoManager?.registerUndo(withTarget: self, expiresAfter: undoExpiration) { target in
            target.closeTabs(ids, action: action)
        }
    }

    private func removeTabs(_ ids: Set<Tab.ID>) {
        let previousIndex = selectedTabIndex ?? 0
        let removedBeforeSelection = tabs.prefix(previousIndex).filter { ids.contains($0.id) }.count
        tabs.removeAll { ids.contains($0.id) }
        guard let id = selectedTabID, ids.contains(id) else { return }
        if tabs.isEmpty {
            deactivateCurrentTab()
            selectedTabID = nil
            surfaceTree = .init()
            titleOverride = nil
            super.focusedSurfaceDidChange(to: nil)
            animateOut()
        } else {
            selectTab(tabs[min(previousIndex - removedBeforeSelection, tabs.count - 1)].id)
        }
    }

    func moveTabToNewWindow(_ id: Tab.ID, at position: NSPoint? = nil) {
        guard hasMultipleTabs, let tab = tabs.first(where: { $0.id == id }) else { return }
        removeTabs([id])
        let controller = TerminalController.newWindow(
            ghostty, tree: tab.tree, position: position, inheritBackgroundOpacity: isBackgroundOpaque)
        controller.titleOverride = tab.titleOverride
        if let view = tab.titleSurface { controller.focusSurface(view) }
    }

    func moveTabToNewWindow(containing surface: Ghostty.SurfaceView) -> Bool {
        guard hasMultipleTabs, let tab = tabs.first(where: { $0.tree.contains(surface) }) else { return false }
        moveTabToNewWindow(tab.id)
        return true
    }

    func removeTabForSplit(_ id: Tab.ID) {
        closeTabs([id], action: "Move Tab to Split")
    }

    func moveTab(_ source: Tab.ID, relativeTo destination: Tab.ID, after: Bool) {
        guard source != destination,
              let from = tabs.firstIndex(where: { $0.id == source }),
              let target = tabs.firstIndex(where: { $0.id == destination }) else { return }
        let insertion = target + (after ? 1 : 0)
        moveTab(from: from, to: insertion - (from < insertion ? 1 : 0))
    }

    private func moveTab(from index: Int, to destination: Int) {
        guard destination != index else { return }
        let tab = tabs.remove(at: index)
        tabs.insert(tab, at: destination)
    }

    private struct DerivedConfig {
        let quickTerminalScreen: QuickTerminalScreen
        let quickTerminalAnimationDuration: Double
        let quickTerminalAutoHide: Bool
        let quickTerminalSpaceBehavior: QuickTerminalSpaceBehavior
        let quickTerminalSize: QuickTerminalSize
        let backgroundOpacity: Double
        let backgroundBlur: Ghostty.Config.BackgroundBlur

        init() {
            self.quickTerminalScreen = .main
            self.quickTerminalAnimationDuration = 0.2
            self.quickTerminalAutoHide = true
            self.quickTerminalSpaceBehavior = .move
            self.quickTerminalSize = QuickTerminalSize()
            self.backgroundOpacity = 1.0
            self.backgroundBlur = .disabled
        }

        init(_ config: Ghostty.Config) {
            self.quickTerminalScreen = config.quickTerminalScreen
            self.quickTerminalAnimationDuration = config.quickTerminalAnimationDuration
            self.quickTerminalAutoHide = config.quickTerminalAutoHide
            self.quickTerminalSpaceBehavior = config.quickTerminalSpaceBehavior
            self.quickTerminalSize = config.quickTerminalSize
            self.backgroundOpacity = config.backgroundOpacity
            self.backgroundBlur = config.backgroundBlur
        }
    }

    /// Hides the dock globally (not just NSApp). This is only used if the quick terminal is
    /// in a conflicting position with the dock.
    private class HiddenDock {
        let previousAutoHide: Bool
        private var hidden: Bool = false

        init() {
            previousAutoHide = Dock.autoHideEnabled
        }

        deinit {
            restore()
        }

        func hide() {
            guard !hidden else { return }
            NSApp.acquirePresentationOption(.autoHideDock)
            Dock.autoHideEnabled = true
            hidden = true
        }

        func restore() {
            guard hidden else { return }
            NSApp.releasePresentationOption(.autoHideDock)
            Dock.autoHideEnabled = previousAutoHide
            hidden = false
        }
    }
}

extension Notification.Name {
    /// The quick terminal did become hidden or visible.
    static let quickTerminalDidChangeVisibility = Notification.Name("QuickTerminalDidChangeVisibility")
}
