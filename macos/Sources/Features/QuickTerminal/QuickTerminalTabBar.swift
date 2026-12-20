import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct QuickTerminalTabBar: View {
    @ObservedObject var controller: QuickTerminalController

    var body: some View {
        if controller.hasMultipleTabs, let surface = controller.tabBarSurface {
            QuickTerminalTabStrip(controller: controller, surface: surface)
        }
    }
}

private struct QuickTerminalTabStrip: View {
    @ObservedObject var controller: QuickTerminalController
    @ObservedObject var surface: Ghostty.SurfaceView
    @State private var draggedTab: UUID?
    @State private var insertion: Insertion?

    private struct Insertion: Equatable {
        let target: UUID
        let after: Bool
    }

    private var displayedTabs: [QuickTerminalController.Tab] {
        var tabs = controller.tabs
        guard let draggedTab, let insertion,
              let source = tabs.firstIndex(where: { $0.id == draggedTab }),
              let target = tabs.firstIndex(where: { $0.id == insertion.target }) else { return tabs }
        let destination = target + (insertion.after ? 1 : 0)
        let tab = tabs.remove(at: source)
        tabs.insert(tab, at: destination - (source < destination ? 1 : 0))
        return tabs
    }

    private var terminalBackground: Color {
        surface.backgroundColor ?? surface.derivedConfig.backgroundColor
    }

    private var foreground: Color {
        NSColor(terminalBackground).isLightColor ? .black : .white
    }

    private var barBackground: Color {
        if controller.isBackgroundOpaque { return terminalBackground }
        // The entire window already has a glass backdrop. Avoid tinting it twice.
        if surface.derivedConfig.backgroundBlur.isGlassStyle { return .clear }
        return terminalBackground.opacity(surface.derivedConfig.backgroundOpacity)
    }

    var body: some View {
        HStack(spacing: 5) {
            GeometryReader { geometry in
                let tabs = displayedTabs
                let spacing: CGFloat = 4
                let available = geometry.size.width - CGFloat(tabs.count - 1) * spacing
                let tabWidth = max(105, available / CGFloat(tabs.count))
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: spacing) {
                            ForEach(tabs) { tab in
                                tabItem(tab)
                                    .frame(width: tabWidth)
                            }
                        }
                        .frame(height: geometry.size.height)
                    }
                    .onAppear {
                        if let id = controller.selectedTabID { proxy.scrollTo(id) }
                    }
                    .onChange(of: controller.selectedTabID) { id in
                        if let id, draggedTab == nil { proxy.scrollTo(id) }
                    }
                }
            }

            Button {
                controller.newTab(nil)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(foreground.opacity(0.75))
                    .frame(width: 26, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("New Tab")
            .accessibilityLabel("New Tab")
        }
        .padding(.horizontal, 6)
        .frame(height: 32)
        .background(barBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(foreground.opacity(0.13))
                .frame(height: 1)
                .allowsHitTesting(false)
        }
    }

    private func tabItem(_ tab: QuickTerminalController.Tab) -> some View {
        let selected = controller.selectedTabID == tab.id
        return QuickTerminalTabItem(
            tab: tab,
            selected: selected,
            isDragged: draggedTab == tab.id,
            background: terminalBackground,
            foreground: foreground,
            select: { controller.selectTab(tab.id) },
            close: { controller.requestCloseTabs([tab.id]) }
        ) { image, hover in
            QuickTerminalTabDragHandle(
                id: tab.id,
                image: image,
                hover: hover,
                select: { controller.selectTab(tab.id) },
                begin: {
                    insertion = nil
                    draggedTab = tab.id
                },
                update: { after in previewMove(relativeTo: tab.id, after: after) },
                commit: commitMove,
                end: { detachPoint in
                    draggedTab = nil
                    insertion = nil
                    if let detachPoint { controller.moveTabToNewWindow(tab.id, at: detachPoint) }
                }
            )
        }
        .contextMenu {
            Button("Rename Tab…") {
                controller.selectTab(tab.id)
                controller.promptTabTitle()
            }
            Button("Move Tab to New Window") { controller.moveTabToNewWindow(tab.id) }
            Divider()
            Button("Close Tab") { controller.requestCloseTabs([tab.id]) }
            Button("Close Other Tabs") {
                controller.requestCloseTabs(Set(controller.tabs.map(\.id)).subtracting([tab.id]))
            }
            Button("Close Tabs to the Right") {
                guard let index = controller.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
                controller.requestCloseTabs(Set(controller.tabs.dropFirst(index + 1).map(\.id)))
            }
            .disabled(controller.tabs.last?.id == tab.id)
        }
    }

    private func previewMove(relativeTo target: UUID, after: Bool) {
        let tabs = displayedTabs
        guard let draggedTab, draggedTab != target,
              let sourceIndex = tabs.firstIndex(where: { $0.id == draggedTab }),
              let targetIndex = tabs.firstIndex(where: { $0.id == target }) else { return }
        let destination = targetIndex + (after ? 1 : 0)
        guard destination - (sourceIndex < destination ? 1 : 0) != sourceIndex else { return }

        // Each midpoint is an insertion boundary, including when a quick
        // pointer movement skips over several neighboring tabs.
        withAnimation(.easeInOut(duration: 0.15)) {
            insertion = Insertion(target: target, after: after)
        }
    }

    private func commitMove() {
        guard let draggedTab else { return }
        if let insertion {
            controller.moveTab(draggedTab, relativeTo: insertion.target, after: insertion.after)
        }
        controller.selectTab(draggedTab)
    }
}

private struct QuickTerminalTabItem: View {
    let tab: QuickTerminalController.Tab
    let selected: Bool
    let isDragged: Bool
    let background: Color
    let foreground: Color
    let select: () -> Void
    let close: () -> Void
    let dragHandle: (@escaping (CGSize) -> NSImage?, @escaping (Bool) -> Void) -> QuickTerminalTabDragHandle
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    var body: some View {
        let showsClose = selected || hovering
        Button(action: select) {
            face(showsClose: showsClose)
                .opacity(isDragged ? 0 : 1)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .overlay {
            dragHandle({ size in
                let renderer = ImageRenderer(content: face(showsClose: true)
                    .frame(width: size.width, height: size.height)
                    .background(background, in: RoundedRectangle(cornerRadius: 6))
                    .environment(\.colorScheme, colorScheme))
                renderer.scale = 2
                return renderer.nsImage
            }, { hovering = $0 })
            .accessibilityHidden(true)
        }
        .overlay(alignment: .leading) {
            if showsClose && !isDragged {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(foreground.opacity(0.65))
                        .frame(width: 22, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close Tab")
                .accessibilityLabel("Close Tab")
                .padding(.leading, 3)
            }
        }
    }

    private func face(showsClose: Bool) -> some View {
        Group {
            if let surface = tab.titleSurface {
                QuickTerminalTabTitle(surface: surface, titleOverride: tab.titleOverride)
            } else {
                Text(tab.titleOverride ?? "Terminal")
            }
        }
        .font(.system(size: 12, weight: selected ? .medium : .regular))
        .foregroundStyle(foreground.opacity(selected ? 0.94 : 0.68))
        .lineLimit(1)
        .truncationMode(.middle)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity)
        .frame(height: 24)
        .background {
            RoundedRectangle(cornerRadius: 6)
                .fill(foreground.opacity(selected ? 0.13 : (showsClose ? 0.06 : 0)))
        }
        .contentShape(Rectangle())
    }
}

private struct QuickTerminalTabTitle: View {
    @ObservedObject var surface: Ghostty.SurfaceView
    let titleOverride: String?

    var body: some View {
        Text(titleOverride ?? (surface.title.isEmpty ? "Terminal" : surface.title))
    }
}

extension UTType {
    static let ghosttyQuickTerminalTab = UTType(exportedAs: "com.mitchellh.ghostty.quick-terminal-tab")
}

/// Use a native drag session so a tab can move across windows and onto split panes.
private struct QuickTerminalTabDragHandle: NSViewRepresentable {
    let id: UUID
    let image: (CGSize) -> NSImage?
    let hover: (Bool) -> Void
    let select: () -> Void
    let begin: () -> Void
    let update: (Bool) -> Void
    let commit: () -> Void
    let end: (NSPoint?) -> Void

    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        view.registerForDraggedTypes([DragView.pasteboardType])
        return view
    }

    func updateNSView(_ view: DragView, context: Context) {
        view.tab = self
    }

    final class DragView: NSView, NSDraggingSource {
        static let pasteboardType = NSPasteboard.PasteboardType(UTType.ghosttyQuickTerminalTab.identifier)
        var tab: QuickTerminalTabDragHandle?
        private var mouseDownPoint: NSPoint?
        private var hoverSelection: Timer?
        private var trackingArea: NSTrackingArea?
        private var escapeMonitor: Any?
        private var cancelled = false

        deinit {
            hoverSelection?.invalidate()
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        }

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseEntered(with event: NSEvent) { tab?.hover(true) }
        override func mouseExited(with event: NSEvent) { tab?.hover(false) }

        override func mouseDown(with event: NSEvent) {
            mouseDownPoint = event.locationInWindow
        }

        override func mouseUp(with event: NSEvent) {
            defer { mouseDownPoint = nil }
            if mouseDownPoint != nil, bounds.contains(convert(event.locationInWindow, from: nil)) { tab?.select() }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start = mouseDownPoint, let tab else { return }
            let point = event.locationInWindow
            guard hypot(point.x - start.x, point.y - start.y) >= 4 else { return }
            mouseDownPoint = nil

            let pasteboard = NSPasteboardItem()
            pasteboard.setData(Data(tab.id.uuidString.utf8), forType: Self.pasteboardType)
            let item = NSDraggingItem(pasteboardWriter: pasteboard)
            item.setDraggingFrame(bounds, contents: tab.image(bounds.size))

            cancelled = false
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                if event.keyCode == 53 { self?.cancelled = true }
                return event
            }
            tab.begin()
            let session = beginDraggingSession(with: [item], event: event, source: self)
            session.animatesToStartingPositionsOnCancelOrFail = false
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .withinApplication ? .move : []
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            if let escapeMonitor {
                NSEvent.removeMonitor(escapeMonitor)
                self.escapeMonitor = nil
            }

            // Like a regular tab, a tab released outside Ghostty's windows
            // becomes its own window. Invalid pane drops leave the tab in place.
            let outside = !NSApp.windows.contains { $0.isVisible && $0.frame.contains(screenPoint) }
            tab?.end(operation.isEmpty && !cancelled && outside ? screenPoint : nil)
        }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            guard let source = sourceID(sender) else { return [] }
            if source != tab?.id {
                // A paused drag opens the destination tab for split drops.
                let timer = Timer(timeInterval: 0.55, repeats: false) { [weak self] _ in
                    self?.tab?.select()
                }
                RunLoop.main.add(timer, forMode: .common)
                hoverSelection = timer
            }
            return draggingUpdated(sender)
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
            guard let source = sourceID(sender) else { return [] }
            scrollNearEdge(at: sender.draggingLocation)
            if source != tab?.id {
                tab?.update(convert(sender.draggingLocation, from: nil).x >= bounds.midX)
            }
            return .move
        }

        override func draggingExited(_ sender: (any NSDraggingInfo)?) {
            stopHoverSelection()
        }

        override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            sourceID(sender) != nil
        }

        override func draggingEnded(_ sender: any NSDraggingInfo) {
            stopHoverSelection()
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            defer { stopHoverSelection() }
            guard sourceID(sender) != nil else { return false }
            tab?.commit()
            return true
        }

        private func scrollNearEdge(at windowPoint: NSPoint) {
            guard let scroll = enclosingScrollView, let document = scroll.documentView else { return }
            let clip = scroll.contentView
            let x = clip.convert(windowPoint, from: nil).x
            let step: CGFloat
            if x < clip.bounds.minX + 24 {
                step = -8
            } else if x > clip.bounds.maxX - 24 {
                step = 8
            } else {
                return
            }
            let nextX = min(max(0, document.bounds.width - clip.bounds.width), max(0, clip.bounds.minX + step))
            guard nextX != clip.bounds.minX else { return }
            clip.scroll(to: NSPoint(x: nextX, y: clip.bounds.minY))
            scroll.reflectScrolledClipView(clip)
        }

        private func sourceID(_ info: any NSDraggingInfo) -> UUID? {
            guard info.draggingSource is DragView,
                  let data = info.draggingPasteboard.data(forType: Self.pasteboardType) else { return nil }
            return UUID(uuidString: String(decoding: data, as: UTF8.self))
        }

        private func stopHoverSelection() {
            hoverSelection?.invalidate()
            hoverSelection = nil
        }
    }
}
