import Cocoa

struct QuickTerminalRestorableState: TerminalRestorable {
    static var version: Int { 2 }
    static var minimumVersion: Int { 1 }

    var tabs: [TabState<Ghostty.SurfaceView>] {
        internalState.tabs ?? [
            .init(tree: internalState.surfaceTree, focusedSurface: internalState.focusedSurface, titleOverride: nil),
        ]
    }

    var selectedIndex: Int { internalState.selectedIndex ?? 0 }

    var screenStateEntries: QuickTerminalScreenStateCache.Entries {
        internalState.screenStateEntries
    }

    private let internalState: InternalState<Ghostty.SurfaceView>

    init(from controller: QuickTerminalController) {
        controller.saveScreenState(exitFullscreen: true)
        self.internalState = controller.pendingRestorationState?.internalState ?? .init(from: controller)
    }

    init(copy other: QuickTerminalRestorableState) {
        self = other
    }

    var baseConfig: Ghostty.SurfaceConfiguration? {
        var config = Ghostty.SurfaceConfiguration()
        config.environmentVariables["GHOSTTY_QUICK_TERMINAL"] = "1"
        return config
    }
}

extension QuickTerminalRestorableState {
    struct TabState<ViewType: NSView & Codable & Identifiable>: Codable {
        let tree: SplitTree<ViewType>
        let focusedSurface: String?
        let titleOverride: String?
    }

    /// Internal State we use to perform unit tests
    ///
    /// Since we can't really change the type of `QuickTerminalRestorableState`
    /// due to `CodableBridge<QuickTerminalRestorableState>` supporting secure coding,
    /// we use an internal type to perform migration and tests
    struct InternalState<ViewType: NSView & Codable & Identifiable>: Codable {
        // MARK: - Version 1 (1.3.0)
        let focusedSurface: String?
        let surfaceTree: SplitTree<ViewType>
        let screenStateEntries: QuickTerminalScreenStateCache.Entries

        // MARK: - Version 2
        var tabs: [TabState<ViewType>]?
        var selectedIndex: Int?
    }
}

extension QuickTerminalRestorableState.InternalState where ViewType == Ghostty.SurfaceView {
    init(from controller: QuickTerminalController) {
        self.init(
            focusedSurface: nil,
            surfaceTree: .init(),
            screenStateEntries: controller.screenStateCache.stateByDisplay,
            tabs: controller.tabs.map { tab in
                .init(tree: tab.tree, focusedSurface: tab.titleSurface?.id.uuidString, titleOverride: tab.titleOverride)
            },
            selectedIndex: controller.tabs.firstIndex { $0.id == controller.selectedTabID },
        )
    }
}
