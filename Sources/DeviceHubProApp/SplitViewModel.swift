import AppKit
import Foundation
import Observation
import SwiftUI
import DeviceHubProKit

/// One main window's split view: two `DeviceWorkspace`s side by side, the
/// active pane the sidebar, inspector, menus and toolbar act on, and the
/// draggable divider between them.
///
/// The second workspace is built exactly as a second window's is
/// (`DeviceWorkspace(services:)`, `AppModel.wireSharedHooks`,
/// `WorkspaceRegistry.register`), so the claims, the session cap, the audio
/// policy and quit's teardown cover it with no change: the active pane's
/// workspace is the registry's focused one (`activate`), the same mechanism
/// a key window uses.
///
/// Pane activation cannot be a SwiftUI gesture: the mirror surface is an
/// AppKit view (`MirrorMetalView`) that answers its own mouse events, so a
/// local event monitor hit-tests the click against the panes' frames
/// (reported by `PaneFrameProbe` in window coordinates) and activates the
/// pane without consuming the event — the device still receives the tap.
@MainActor
@Observable
final class SplitViewModel {
    enum Pane: Hashable, Sendable {
        case primary, secondary
    }

    /// The window's own workspace: the left pane, and the window chrome's
    /// owner (its binder, level applier and close delegate).
    let primary: DeviceWorkspace
    /// The right pane's workspace; nil while the window shows one device.
    private(set) var second: DeviceWorkspace?
    /// The pane the sidebar, inspector, menus and toolbar act on.
    private(set) var activePane: Pane = .primary
    /// The left pane's share of the stage area, 0.25…0.75, remembered
    /// across launches. The layout additionally keeps both panes at least
    /// `minPaneWidth` wide (`clampedFraction(_:total:)`).
    var dividerFraction: CGFloat {
        didSet {
            let clamped = Self.clampedShare(dividerFraction)
            if clamped != dividerFraction { dividerFraction = clamped }
            defaults.set(Double(clamped), forKey: Self.fractionKey)
        }
    }

    /// The panes' frames in window coordinates (AppKit, bottom-left
    /// origin), reported by their probes; the click monitor hit-tests
    /// against them. Not observed: writing a frame never re-renders.
    @ObservationIgnored private var paneFrames: [Pane: CGRect] = [:]
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var clickMonitor: Any?

    static let fractionKey = "splitDividerFraction"
    /// The narrowest a pane may be dragged (the stage's own minimum,
    /// `LogFocusSplit.minStage`'s number).
    static let minPaneWidth: CGFloat = 280

    init(primary: DeviceWorkspace, defaults: UserDefaults) {
        self.primary = primary
        self.defaults = defaults
        let stored = defaults.object(forKey: Self.fractionKey) as? Double
        self.dividerFraction = Self.clampedShare(CGFloat(stored ?? 0.5))
    }

    var isSplit: Bool { second != nil }

    /// The workspace the window's device-facing surface acts on.
    var activeWorkspace: DeviceWorkspace {
        activePane == .secondary ? (second ?? primary) : primary
    }

    func workspace(for pane: Pane) -> DeviceWorkspace? {
        pane == .primary ? primary : second
    }

    func pane(of workspace: DeviceWorkspace) -> Pane? {
        if workspace === primary { return .primary }
        if let second, workspace === second { return .secondary }
        return nil
    }

    // MARK: - Opening and closing

    /// Opens the right pane on `selection` (nil: No Selection, the user
    /// picks next), and activates it. The multi-window switch gates it:
    /// off, the window keeps its one workspace. A log focus on the left
    /// pane ends first — it hides the sidebar window-wide and cannot be
    /// offered per pane.
    func openSplit(selection: DeviceSelection?, model: AppModel) {
        guard second == nil, primary.services.launchOptions.multiWindowEnabled else { return }
        if primary.window.isLogFocus { primary.window.exitLogFocus() }
        let workspace = DeviceWorkspace(services: model.services)
        model.wireSharedHooks(workspace)
        model.registry.register(workspace)
        if let selection { workspace.deviceSelection = selection }
        second = workspace
        installClickMonitor()
        activate(.secondary)
    }

    /// The sidebar's "Open in Split": opens the split on the row, or, with
    /// the split already open, puts the row in the inactive pane and
    /// activates that pane.
    func openOrFocus(selection: DeviceSelection, model: AppModel) {
        guard let second else {
            openSplit(selection: selection, model: model)
            return
        }
        let target = activePane == .primary ? second : primary
        target.deviceSelection = selection
        activate(pane(of: target) ?? .primary)
    }

    /// The View menu's toggle and the toolbar's leading button: ends the
    /// right pane. A running recording there asks first, exactly as the
    /// window's own close does; the teardown then finalizes it the same way
    /// (`.windowClosed`).
    func closeSplit() {
        guard let second else { return }
        if second.media.isRecording {
            let alert = NSAlert()
            alert.messageText = "Stop recording and save?"
            alert.informativeText = "Closing the split stops the recording in progress."
            alert.addButton(withTitle: "Stop & Save")
            alert.addButton(withTitle: "Cancel")
            alert.alertStyle = .warning
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        tearDownSecond()
        primary.registry?.focusedID = primary.id
    }

    /// The window's close, after its delegate asked about every recording
    /// (both panes): the right pane goes with it, no second question.
    func tearDownSecondForWindowClose() {
        tearDownSecond()
    }

    private func tearDownSecond() {
        removeClickMonitor()
        second?.closeForWindow()
        second = nil
        activePane = .primary
        paneFrames = [:]
    }

    // MARK: - Activation

    /// Makes `pane` the one the window acts on: the registry's focused
    /// workspace moves with it, which carries the in-app audio
    /// (`applyAudioPolicy` on every workspace) and the soft keyboard
    /// (`onFocusChange`), the same as a window becoming key.
    func activate(_ pane: Pane) {
        guard let workspace = workspace(for: pane) else { return }
        activePane = pane
        workspace.registry?.focusedID = workspace.id
    }

    // MARK: - Pane frames and the click monitor

    func setFrame(_ frame: CGRect, for pane: Pane) {
        paneFrames[pane] = frame
    }

    /// The pane whose frame contains the window-coordinate point, nil
    /// outside both (the sidebar, the toolbar, the inspector, the divider).
    /// Pure over the recorded frames, for the monitor and for tests.
    func pane(atWindowPoint point: CGPoint) -> Pane? {
        if let frame = paneFrames[.secondary], frame.contains(point) { return .secondary }
        if let frame = paneFrames[.primary], frame.contains(point) { return .primary }
        return nil
    }

    private func installClickMonitor() {
        guard clickMonitor == nil else { return }
        // Activate on mouse-UP, not mouse-down: activating re-renders the
        // window (inspector/sidebar/hairline follow the active pane), and a
        // re-render mid-gesture moves the mirror under the pointer, turning
        // a stationary tap into a swipe the phone scrolls instead of taps.
        // The tap itself routes through the pane's own workspace regardless
        // of which pane is active, so deferring activation costs nothing.
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp, .rightMouseUp]) { [weak self] event in
            guard let self, self.isSplit,
                  let window = event.window,
                  window === self.primary.window.mainNSWindow,
                  window.attachedSheet == nil,
                  let pane = self.pane(atWindowPoint: event.locationInWindow)
            else { return event }
            self.activate(pane)
            return event
        }
    }

    private func removeClickMonitor() {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
    }

    // MARK: - The divider's math

    /// The stored share, kept in 0.25…0.75.
    static func clampedShare(_ fraction: CGFloat) -> CGFloat {
        min(max(fraction, 0.25), 0.75)
    }

    /// The share the layout applies at a stage area `total` points wide:
    /// the stored clamp, and both panes at least `minPaneWidth` while the
    /// area allows it. An area too narrow for two minimum panes keeps the
    /// middle (the window's own minimum size is what keeps it usable).
    static func clampedFraction(_ fraction: CGFloat, total: CGFloat) -> CGFloat {
        let share = clampedShare(fraction)
        guard total > 2 * minPaneWidth else { return 0.5 }
        let lower = max(0.25, minPaneWidth / total)
        let upper = min(0.75, 1 - minPaneWidth / total)
        return min(max(share, lower), upper)
    }
}

/// The draggable rule between the split's panes: the same drag pattern as
/// `LogFocusSplit`'s divider (a 9 pt hit area over the hairline, the
/// resize cursor, a global-space drag), plus a double-click back to the
/// middle.
struct SplitDivider: View {
    @Binding var fraction: CGFloat
    /// The stage area's width, for the minimum-pane clamp while dragging.
    let totalWidth: CGFloat
    @State private var dragStartFraction: CGFloat?

    var body: some View {
        Divider()
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = dragStartFraction ?? fraction
                                dragStartFraction = start
                                fraction = SplitViewModel.clampedFraction(
                                    start + value.translation.width / max(totalWidth, 1),
                                    total: totalWidth
                                )
                            }
                            .onEnded { _ in dragStartFraction = nil }
                    )
                    .onTapGesture(count: 2) { fraction = 0.5 }
            }
            .accessibilityLabel("Split divider")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: fraction = SplitViewModel.clampedShare(fraction + 0.05)
                case .decrement: fraction = SplitViewModel.clampedShare(fraction - 0.05)
                @unknown default: break
                }
            }
    }
}

/// Reports its own frame in window coordinates (AppKit, bottom-left
/// origin — the same space as `NSEvent.locationInWindow`) whenever it
/// changes, so the split's click monitor can hit-test the panes. A
/// background: it draws nothing and takes no hits away from the stage.
struct PaneFrameProbe: NSViewRepresentable {
    let onFrame: (CGRect) -> Void

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onFrame = onFrame
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.onFrame = onFrame
    }

    final class ProbeView: NSView {
        var onFrame: (CGRect) -> Void = { _ in }
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            guard window != nil else { return }
            postsFrameChangedNotifications = true
            observer = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: self,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.report() }
            }
            report()
        }

        override func layout() {
            super.layout()
            report()
        }

        private func report() {
            guard window != nil else { return }
            onFrame(convert(bounds, to: nil))
        }
    }
}