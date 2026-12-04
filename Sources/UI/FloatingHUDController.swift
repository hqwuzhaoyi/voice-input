import AppKit
import Observation
import SwiftUI

/// Manages the non-activating borderless `NSPanel` for `FloatingHUDView`.
/// Never steals keyboard focus from the active target application.
@MainActor
final class FloatingHUDController {
    private let coordinator: AppCoordinator
    private let panel: NSPanel
    private let hostingView: NSHostingView<FloatingHUDView>
    private var isObserving = false
    private var lastTargetFrame: NSRect = .zero

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator

        let rootView = FloatingHUDView(coordinator: coordinator)
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.sizingOptions = [.intrinsicContentSize]
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.isOpaque = false
        self.hostingView = hostingView

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 68),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovableByWindowBackground = false
        panel.contentView = hostingView
        self.panel = panel
    }

    func start() {
        guard !isObserving else { return }
        isObserving = true
        syncPanelVisibilityAndFrame()
        observeCoordinator()
    }

    func syncNow() {
        syncPanelVisibilityAndFrame()
    }

    private func observeCoordinator() {
        withObservationTracking {
            _ = coordinator.hudState
            _ = coordinator.settings.hudPosition
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving else { return }
                self.syncPanelVisibilityAndFrame()
                self.observeCoordinator()
            }
        }
    }

    private func syncPanelVisibilityAndFrame() {
        if coordinator.hudState == .idle {
            lastTargetFrame = .zero
            if panel.isVisible {
                panel.orderOut(nil)
            }
            return
        }

        hostingView.invalidateIntrinsicContentSize()
        hostingView.layoutSubtreeIfNeeded()
        let fitting = hostingView.fittingSize
        let size = NSSize(
            width: max(32, ceil(fitting.width)),
            height: max(32, ceil(fitting.height))
        )

        let screen = targetScreen()
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let originX = visibleFrame.midX - size.width / 2
        let originY: CGFloat = switch coordinator.settings.hudPosition {
        case .bottomCenter:
            visibleFrame.minY + 28
        case .topCenter:
            visibleFrame.maxY - size.height - 20
        }

        let targetFrame = NSRect(x: round(originX), y: round(originY), width: size.width, height: size.height)
        if !panel.isVisible || !Self.framesApproximatelyEqual(lastTargetFrame, targetFrame) {
            lastTargetFrame = targetFrame
            panel.setFrame(targetFrame, display: true)
        }

        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    private static func framesApproximatelyEqual(_ lhs: NSRect, _ rhs: NSRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= 0.5
            && abs(lhs.origin.y - rhs.origin.y) <= 0.5
            && abs(lhs.size.width - rhs.size.width) <= 0.5
            && abs(lhs.size.height - rhs.size.height) <= 0.5
    }

    private func targetScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        if let underCursor = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            return underCursor
        }
        return NSScreen.main ?? NSScreen.screens.first
    }
}
