import SwiftUI
import AppKit
import Observation
import FlowCore

// MARK: - Pill Visual Tokens

enum PillPalette {
    static let notchBlack = Color.black
    static let capsuleBlack = Color(red: 0.055, green: 0.078, blue: 0.115).opacity(0.96)
    static let capsuleStroke = Color.white.opacity(0.18)
    static let voiceWhite = Color(red: 245.0 / 255.0, green: 245.0 / 255.0, blue: 247.0 / 255.0)
    static let glacier = Color(red: 111.0 / 255.0, green: 214.0 / 255.0, blue: 255.0 / 255.0)
    static let caution = Color(red: 1.0, green: 214.0 / 255.0, blue: 10.0 / 255.0)
}

// MARK: - Pill Geometry (Notch, Top Floating Capsule, Bottom Floating Capsule × Standard / Compact)

struct NotchGeometry: Equatable {
    var hasNotch: Bool
    var isFloatingCapsule: Bool
    var isBottomAnchored: Bool
    var isCompact: Bool
    var notchWidth: CGFloat
    var notchHeight: CGFloat
    var topMargin: CGFloat
    var bottomMargin: CGFloat

    static let fallback = NotchGeometry(
        hasNotch: false,
        isFloatingCapsule: false,
        isBottomAnchored: false,
        isCompact: false,
        notchWidth: 0,
        notchHeight: 28,
        topMargin: 0,
        bottomMargin: 0
    )

    init(
        hasNotch: Bool,
        isFloatingCapsule: Bool = false,
        isBottomAnchored: Bool = false,
        isCompact: Bool = false,
        notchWidth: CGFloat,
        notchHeight: CGFloat,
        topMargin: CGFloat = 0,
        bottomMargin: CGFloat = 0
    ) {
        self.hasNotch = hasNotch
        self.isFloatingCapsule = isFloatingCapsule
        self.isBottomAnchored = isBottomAnchored
        self.isCompact = isCompact
        self.notchWidth = notchWidth
        self.notchHeight = notchHeight
        self.topMargin = topMargin
        self.bottomMargin = bottomMargin
    }

    init(screen: NSScreen, style: IndicatorStyle = .notchPill, size: IndicatorSize = .standard) {
        let topInset = screen.safeAreaInsets.top
        let menuBar = screen.frame.maxY - screen.visibleFrame.maxY
        let barHeight = menuBar > 0 ? menuBar : NSStatusBar.system.thickness
        self.isCompact = (size == .compact)

        switch style {
        case .floatingCapsule:
            hasNotch = false
            isFloatingCapsule = true
            isBottomAnchored = false
            notchWidth = 0
            notchHeight = isCompact ? 30 : 36
            topMargin = max(topInset, barHeight) + 10
            bottomMargin = 0

        case .bottomCapsule:
            hasNotch = false
            isFloatingCapsule = true
            isBottomAnchored = true
            notchWidth = 0
            notchHeight = isCompact ? 30 : 36
            topMargin = 0
            // Float comfortably higher above the Dock so it feels balanced in the lower-center visual zone
            bottomMargin = (screen.visibleFrame.minY - screen.frame.minY) + 48

        case .notchPill:
            isBottomAnchored = false
            bottomMargin = 0
            if topInset > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
                hasNotch = true
                isFloatingCapsule = false
                notchWidth = max(0, screen.frame.width - left.width - right.width)
                notchHeight = topInset
                topMargin = 0
            } else {
                hasNotch = false
                isFloatingCapsule = false
                notchWidth = 0
                notchHeight = barHeight
                topMargin = 0
            }
        }
    }

    /// Generous in Standard mode (timer + label with zero clipping); sleek in Compact mode (6-bar trail + timer).
    var wing: CGFloat { isCompact ? 76 : 114 }
    var drawerHeight: CGFloat { isCompact ? 44 : 46 }
    var livePreviewHeight: CGFloat { 56 }
    static let maxEar: CGFloat = 8
    static let shadowPad: CGFloat = 24
    static let micBadgeAllowance: CGFloat = 40

    func size(for phase: NotchPillModel.Phase, hasNoticeDrawer: Bool, hasLivePreview: Bool = false) -> CGSize {
        switch phase {
        case .tucked:
            if isFloatingCapsule {
                // Option 2 (Dynamic Unfurl): start/end as a compact circular center orb
                return CGSize(width: compactSize.height, height: compactSize.height)
            }
            return hasNotch ? CGSize(width: max(0, notchWidth - 2), height: notchHeight) : CGSize(width: 140, height: 0)
        case .compact:
            if hasNoticeDrawer {
                let targetWidth: CGFloat = isFloatingCapsule ? (isCompact ? 352 : 384) : max(compactSize.width, 368)
                return CGSize(width: targetWidth, height: compactSize.height + drawerHeight)
            }
            if hasLivePreview {
                let targetWidth: CGFloat = isFloatingCapsule ? (isCompact ? 344 : 396) : max(compactSize.width, 396)
                return CGSize(width: targetWidth, height: compactSize.height + livePreviewHeight)
            }
            return compactSize
        case .expanded:
            let extraPreview: CGFloat = (!hasNoticeDrawer && hasLivePreview) ? livePreviewHeight : 0
            let targetWidth: CGFloat = isFloatingCapsule
                ? (hasLivePreview ? (isCompact ? 356 : 404) : (isCompact ? 352 : 384))
                : max(compactSize.width, hasLivePreview ? 404 : 368)
            return CGSize(width: targetWidth, height: compactSize.height + drawerHeight + extraPreview)
        }
    }

    var compactSize: CGSize {
        if isFloatingCapsule {
            return isCompact ? CGSize(width: 158, height: 30) : CGSize(width: 204, height: 36)
        }
        return hasNotch
            ? CGSize(width: notchWidth + wing * 2, height: notchHeight)
            : (isCompact ? CGSize(width: 158, height: max(notchHeight + 2, 30)) : CGSize(width: 204, height: max(notchHeight + 6, 36)))
    }

    func earRadius(for phase: NotchPillModel.Phase) -> CGFloat {
        if isFloatingCapsule { return 0 }
        switch phase {
        case .tucked: return 0
        case .compact: return 6
        case .expanded: return Self.maxEar
        }
    }

    func bottomRadius(for phase: NotchPillModel.Phase, hasLivePreview: Bool = false) -> CGFloat {
        if isFloatingCapsule {
            if phase == .expanded || hasLivePreview {
                return 16
            }
            return isCompact ? 15 : 18
        }
        switch phase {
        case .tucked: return hasNotch ? 9 : 0
        case .compact: return hasLivePreview ? 18 : (hasNotch ? 12 : 14)
        case .expanded: return 18
        }
    }

    var panelCanvasSize: CGSize {
        let s = size(for: .expanded, hasNoticeDrawer: false, hasLivePreview: true)
        let verticalPad = isBottomAnchored ? Self.shadowPad * 2 : Self.shadowPad
        return CGSize(
            width: s.width + Self.maxEar * 2 + Self.shadowPad * 2,
            height: s.height + verticalPad + Self.micBadgeAllowance
        )
    }
}

@MainActor
@Observable
final class NotchPillModel {
    enum Phase: Equatable { case tucked, compact, expanded }
    var phase: Phase = .tucked
    var geometry: NotchGeometry = .fallback
    var hasNoticeDrawer: Bool = false
    var hasLivePreview: Bool = false
    var contentOpacity: Double = 1.0
}

// MARK: - Non-Activating Pill Controller

private final class QuartzRectBox: @unchecked Sendable {
    private let lock = NSLock()
    private var rect: CGRect?
    func set(_ r: CGRect?) { lock.withLock { rect = r } }
    func get() -> CGRect? { lock.withLock { rect } }
}

@MainActor
final class NotchPillController {
    private let controller: AppController
    private let model = NotchPillModel()
    private nonisolated let quartzRectBox = QuartzRectBox()
    private var panel: NotchPanel?
    private var isPresented = false
    private var centerX: CGFloat = 0
    private var topY: CGFloat = 0
    private var bottomY: CGFloat = 0
    private var anchorDisplayID: CGDirectDisplayID?
    private var collapseTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private var visibilityTask: Task<Void, Never>?
    private var screenObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var indicatorStyle: IndicatorStyle = .notchPill
    private var indicatorSize: IndicatorSize = .standard

    init(controller: AppController) {
        self.controller = controller
        self.indicatorStyle = controller.settings.indicatorStyle
        self.indicatorSize = controller.settings.indicatorSize
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reanchor() }
        }
        // Full-screen Spaces and Stage Manager sets can change without a display change.
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            let observer = NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.reanchor() }
            }
            workspaceObservers.append(observer)
        }
    }

    func invalidate() {
        isPresented = false
        visibilityTask?.cancel()
        quartzRectBox.set(nil)
        collapseTask?.cancel()
        collapseTask = nil
        hideTask?.cancel()
        hideTask = nil
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
            screenObserver = nil
        }
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        panel?.orderOut(nil)
    }

    func updateAppearance(style: IndicatorStyle, size: IndicatorSize) {
        guard indicatorStyle != style || indicatorSize != size else { return }
        indicatorStyle = style
        indicatorSize = size
        if isPresented {
            reanchor()
        }
    }

    func updateIndicatorStyle(_ style: IndicatorStyle) {
        updateAppearance(style: style, size: indicatorSize)
    }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var appearAnimation: Animation { .spring(response: 0.35, dampingFraction: 0.84) }
    private var expandAnimation: Animation { .spring(response: 0.28, dampingFraction: 0.86) }
    private var tuckAnimation: Animation { .spring(response: 0.26, dampingFraction: 0.92) }

    private var isCompactCopiedNotice: Bool {
        if case .notice(let message, let canCopy, let isWarning) = controller.phase {
            return message == "Copied" && !canCopy && !isWarning
        }
        return false
    }

    private var phaseRequiresDrawer: Bool {
        switch controller.phase {
        case .cancelRecovery:
            return true
        case .notice:
            return !isCompactCopiedNotice
        default:
            return false
        }
    }

    private var canExpandOnHover: Bool {
        switch controller.phase {
        case .listening, .transcribing, .polishing, .cancelRecovery:
            return true
        case .notice:
            return model.hasNoticeDrawer
        default:
            return false
        }
    }

    private var phaseShowsLivePreview: Bool {
        guard controller.settings.showLivePreviewInPill,
              !controller.livePreviewText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        if case .listening = controller.phase {
            return true
        }
        return false
    }

    func updateLivePreviewPresence() {
        let next = phaseShowsLivePreview
        guard model.hasLivePreview != next else {
            if isPresented { syncQuartzRect() }
            return
        }
        if reduceMotion {
            model.hasLivePreview = next
        } else {
            withAnimation(expandAnimation) {
                model.hasLivePreview = next
            }
        }
        if isPresented {
            syncQuartzRect()
        }
    }

    func currentPillCocoaRect() -> NSRect? {
        guard isPresented, model.phase != .tucked else { return nil }
        return pillScreenRect(for: model.phase)
    }

    func present() {
        hideTask?.cancel()
        let nextHasDrawer = phaseRequiresDrawer
        let nextHasLive = phaseShowsLivePreview

        if isPresented {
            // Re-anchor to the active pointer screen when a new dictation starts while an older notice is still visible
            if case .listening = controller.phase, let screen = targetScreen() {
                let nextDisplayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
                if nextDisplayID != anchorDisplayID {
                    anchor(to: screen)
                    positionPanel()
                }
            }
            let nextPhase: NotchPillModel.Phase
            if nextHasDrawer && model.phase == .compact {
                nextPhase = .expanded
            } else if !canExpandOnHover && model.phase == .expanded {
                collapseTask?.cancel()
                collapseTask = nil
                nextPhase = .compact
            } else {
                nextPhase = model.phase
            }

            if model.hasNoticeDrawer != nextHasDrawer || model.hasLivePreview != nextHasLive || model.phase != nextPhase {
                if reduceMotion {
                    model.hasNoticeDrawer = nextHasDrawer
                    model.hasLivePreview = nextHasLive
                    model.phase = nextPhase
                } else {
                    withAnimation(expandAnimation) {
                        model.hasNoticeDrawer = nextHasDrawer
                        model.hasLivePreview = nextHasLive
                        model.phase = nextPhase
                    }
                }
                syncQuartzRect()
            }
            showPanel()
            return
        }

        model.hasNoticeDrawer = nextHasDrawer
        model.hasLivePreview = nextHasLive

        guard let screen = targetScreen() else { return }
        anchor(to: screen)
        if panel == nil { panel = makePanel() }
        isPresented = true

        let targetPhase: NotchPillModel.Phase = model.hasNoticeDrawer ? .expanded : .compact
        if reduceMotion {
            model.phase = targetPhase
            model.contentOpacity = 0
            positionPanel()
            showPanel()
            withAnimation(.easeOut(duration: 0.14)) {
                model.contentOpacity = 1
            }
            syncQuartzRect()
        } else {
            model.phase = .tucked
            model.contentOpacity = model.geometry.isFloatingCapsule ? 0 : 1
            positionPanel()
            showPanel()
            // Dynamic Unfurl on the very next display frame (~8 ms): orb pops in and expands horizontally
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.isPresented, self.model.phase == .tucked else { return }
                    withAnimation(self.appearAnimation) {
                        self.model.phase = self.model.hasNoticeDrawer ? .expanded : .compact
                    }
                    if self.model.geometry.isFloatingCapsule {
                        withAnimation(.easeOut(duration: 0.18).delay(0.08)) {
                            self.model.contentOpacity = 1
                        }
                    }
                    self.syncQuartzRect()
                }
            }
        }
    }

    func dismiss() {
        guard isPresented else { return }
        isPresented = false
        visibilityTask?.cancel()
        collapseTask?.cancel()
        collapseTask = nil
        model.hasNoticeDrawer = false
        model.hasLivePreview = false
        quartzRectBox.set(nil)

        if reduceMotion {
            withAnimation(.easeIn(duration: 0.14)) {
                model.contentOpacity = 0
            }
            hideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(160))
                guard let self, !Task.isCancelled, !self.isPresented else { return }
                self.model.phase = .tucked
                self.panel?.orderOut(nil)
            }
        } else {
            if model.geometry.isFloatingCapsule {
                withAnimation(.easeOut(duration: 0.08)) {
                    model.contentOpacity = 0
                }
            }
            withAnimation(tuckAnimation) { model.phase = .tucked }
            hideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard let self, !Task.isCancelled, !self.isPresented else { return }
                self.panel?.orderOut(nil)
            }
        }
    }

    /// Lock-protected, deadlock-free Quartz top-left pill rect safe to query from the CGEventTap thread.
    nonisolated func currentPillQuartzRect() -> CGRect? {
        quartzRectBox.get()
    }

    private func syncQuartzRect() {
        guard isPresented, model.phase != .tucked,
              let primaryHeight = NSScreen.screens.first?.frame.height else {
            quartzRectBox.set(nil)
            return
        }
        let cocoaRect = pillScreenRect(for: model.phase)
        let quartzY = primaryHeight - cocoaRect.maxY
        quartzRectBox.set(CGRect(x: cocoaRect.minX, y: quartzY, width: cocoaRect.width, height: cocoaRect.height))
    }

    private func hoverChanged(_ inside: Bool) {
        guard isPresented, model.phase != .tucked else { return }
        if inside {
            guard canExpandOnHover else { return }
            collapseTask?.cancel()
            collapseTask = nil
            guard model.phase != .expanded else { return }
            if reduceMotion {
                model.phase = .expanded
            } else {
                withAnimation(expandAnimation) { model.phase = .expanded }
            }
            syncQuartzRect()
        } else {
            guard !model.hasNoticeDrawer else { return }
            collapseTask?.cancel()
            collapseTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(220))
                while let self, !Task.isCancelled, self.isPresented, self.model.phase == .expanded,
                      self.pointerIsOverPill() {
                    try? await Task.sleep(for: .milliseconds(140))
                }
                guard let self, !Task.isCancelled, self.isPresented, self.model.phase == .expanded, !self.model.hasNoticeDrawer else { return }
                if self.reduceMotion {
                    self.model.phase = .compact
                } else {
                    withAnimation(self.expandAnimation) { self.model.phase = .compact }
                }
                self.syncQuartzRect()
            }
        }
    }

    private func targetScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private func pointerIsOverPill() -> Bool {
        pillScreenRect(for: .expanded).insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation)
    }

    private func anchor(to screen: NSScreen) {
        let geometry = NotchGeometry(screen: screen, style: indicatorStyle, size: indicatorSize)
        model.geometry = geometry
        topY = screen.frame.maxY - geometry.topMargin
        bottomY = screen.frame.minY + geometry.bottomMargin
        if geometry.hasNotch, let left = screen.auxiliaryTopLeftArea {
            centerX = screen.frame.minX + left.width + geometry.notchWidth / 2
        } else {
            centerX = screen.frame.midX
        }
        anchorDisplayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    private func reanchor() {
        guard isPresented else { return }
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == anchorDisplayID
        }) ?? targetScreen() else { return }
        anchor(to: screen)
        positionPanel()
        showPanel()
    }

    private func positionPanel() {
        guard let panel else { return }
        let canvas = model.geometry.panelCanvasSize
        let y: CGFloat = model.geometry.isBottomAnchored
            ? (bottomY - NotchGeometry.shadowPad)
            : (topY - canvas.height)
        let frame = NSRect(
            x: (centerX - canvas.width / 2).rounded(),
            y: y.rounded(),
            width: canvas.width,
            height: canvas.height
        )
        panel.setFrame(frame, display: true)
        syncQuartzRect()
    }

    private func pillScreenRect(for phase: NotchPillModel.Phase) -> NSRect {
        let size = model.geometry.size(for: phase, hasNoticeDrawer: model.hasNoticeDrawer, hasLivePreview: model.hasLivePreview)
        let width = size.width + model.geometry.earRadius(for: phase) * 2
        let y = model.geometry.isBottomAnchored ? bottomY : (topY - size.height)
        return NSRect(x: centerX - width / 2, y: y, width: width, height: size.height)
    }

    // A panel can have the correct frame and alpha yet be absent from the current Space.
    var isOnScreen: Bool {
        guard isPresented, let panel, panel.isVisible, panel.isOnActiveSpace else { return false }
        return NSWindow.windowNumbers(options: [])?.contains(NSNumber(value: panel.windowNumber)) == true
    }

    private func showPanel() {
        guard isPresented, let panel else { return }
        panel.orderFrontRegardless()
        visibilityTask?.cancel()
        visibilityTask = Task { @MainActor [weak self] in
            // A Space transition can detach a window after the first successful order.
            // Check only while presenting and verify each repair before declaring success.
            var delay = 120
            var misses = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, let self, self.isPresented, let panel = self.panel else { return }
                if self.isOnScreen {
                    misses = 0
                    delay = 1_000
                    continue
                }
                guard misses < 2 else {
                    DiagnosticLogger.shared.warn("window", "pill.offscreen", fields: ["hidden": "\(NSApp.isHidden)"])
                    return
                }
                // Never leave a replacement tied to one Space for the next dictation.
                panel.orderOut(nil)
                self.panel = self.makePanel()
                self.positionPanel()
                self.panel?.orderFrontRegardless()
                misses += 1
                delay = 350
            }
        }
    }

    private func makePanel() -> NotchPanel {
        let panel = NotchPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 40),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        // Launch Services can start Scribe hidden. Keep only this indicator independent
        // of app hiding, without revealing Settings or activating the app.
        panel.canHide = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none

        let root = CadencePillView(
            controller: controller,
            model: model,
            onHover: { [weak self] inside in self?.hoverChanged(inside) }
        )
        let host = NotchHostingView(rootView: root, model: model)
        host.sizingOptions = []
        panel.contentView = host
        return panel
    }
}

final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class NotchHostingView<Content: View>: NSHostingView<Content> {
    private let model: NotchPillModel

    init(rootView: Content, model: NotchPillModel) {
        self.model = model
        super.init(rootView: rootView)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    @available(*, unavailable) required init(rootView: Content) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let phase = model.phase
        guard phase != .tucked else { return nil }
        let g = model.geometry
        let size = g.size(for: phase, hasNoticeDrawer: model.hasNoticeDrawer, hasLivePreview: model.hasLivePreview)
        let width = size.width + g.earRadius(for: phase) * 2
        let localPoint = convert(point, from: superview)
        let pillMinX = (bounds.width - width) / 2
        let pillY: CGFloat
        if g.isBottomAnchored {
            pillY = isFlipped ? (bounds.height - NotchGeometry.shadowPad - size.height) : NotchGeometry.shadowPad
        } else {
            pillY = isFlipped ? 0 : (bounds.height - size.height)
        }
        let pillRect = NSRect(x: pillMinX, y: pillY, width: width, height: size.height)
        guard pillRect.insetBy(dx: -2, dy: -2).contains(localPoint) else { return nil }
        return super.hitTest(point)
    }
}

struct NotchShape: Shape {
    var topRadius: CGFloat
    var bottomRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topRadius, bottomRadius) }
        set {
            topRadius = newValue.first
            bottomRadius = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        var p = Path()
        guard rect.width > 0, rect.height > 0 else { return p }
        let t = max(0, min(topRadius, rect.height / 2, rect.width / 4))
        let bodyMinX = rect.minX + t
        let bodyMaxX = rect.maxX - t
        let b = max(0, min(bottomRadius, (bodyMaxX - bodyMinX) / 2, rect.height - t))

        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: bodyMinX, y: rect.minY + t), control: CGPoint(x: bodyMinX, y: rect.minY))
        p.addLine(to: CGPoint(x: bodyMinX, y: rect.maxY - b))
        p.addArc(tangent1End: CGPoint(x: bodyMinX, y: rect.maxY), tangent2End: CGPoint(x: bodyMinX + b, y: rect.maxY), radius: b)
        p.addLine(to: CGPoint(x: bodyMaxX - b, y: rect.maxY))
        p.addArc(tangent1End: CGPoint(x: bodyMaxX, y: rect.maxY), tangent2End: CGPoint(x: bodyMaxX, y: rect.maxY - b), radius: b)
        p.addLine(to: CGPoint(x: bodyMaxX, y: rect.minY + t))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY), control: CGPoint(x: bodyMaxX, y: rect.minY))
        p.closeSubpath()
        return p
    }
}

// MARK: - 60-120 fps ProMotion Fluid Acoustic Waves (Canvas-drawn, zero idle GPU)

@MainActor
private final class FluidWaveState {
    var smoothedLevel: Double = 0
    var lastTime: TimeInterval = 0

    func step(target: Double, now: TimeInterval) -> Double {
        let dt = lastTime == 0 ? (1.0 / 60.0) : min(0.05, max(0.001, now - lastTime))
        lastTime = now
        // Fast attack so voice onset feels instantaneous; silky decay so bars flow like liquid
        let rate = target > smoothedLevel ? 24.0 : 9.5
        let alpha = 1.0 - exp(-dt * rate)
        smoothedLevel += (target - smoothedLevel) * alpha
        return smoothedLevel
    }
}

private struct ListeningWaveView: View {
    let controller: AppController
    let handsFree: Bool
    let barCount: Int
    let maxHeight: CGFloat
    let wideCapsule: Bool
    let reduceMotion: Bool
    let isStaticPreview: Bool

    @State private var motion = FluidWaveState()

    private var barWidth: CGFloat { wideCapsule ? (barCount <= 14 ? 2.5 : 2.8) : (barCount <= 8 ? 2.3 : 2.5) }
    private var barSpacing: CGFloat { wideCapsule ? (barCount <= 14 ? 2.8 : 3.1) : (barCount <= 8 ? 2.4 : 2.6) }
    private var totalWidth: CGFloat { CGFloat(barCount) * barWidth + CGFloat(max(0, barCount - 1)) * barSpacing }

    var body: some View {
        if isStaticPreview || reduceMotion {
            staticCanvas
                .frame(width: totalWidth, height: maxHeight)
        } else {
            TimelineView(.animation) { context in
                let now = context.date.timeIntervalSinceReferenceDate
                let rawTarget = Double(controller.levelHistory.last ?? 0)
                let smoothed = motion.step(target: rawTarget, now: now)
                fluidCanvas(phase: now, level: smoothed)
            }
            .frame(width: totalWidth, height: maxHeight)
        }
    }

    private var waveInk: GraphicsContext.Shading {
        let colors = handsFree
            ? [Color.blue, PillPalette.glacier, PillPalette.glacier]
            : [PillPalette.glacier, Color(red: 0.66, green: 0.80, blue: 1), PillPalette.voiceWhite]
        return .linearGradient(Gradient(colors: colors), startPoint: .zero,
                               endPoint: CGPoint(x: totalWidth, y: 0))
    }

    private func fluidCanvas(phase: TimeInterval, level: Double) -> some View {
        let count = barCount
        let center = Double(count - 1) / 2.0
        let bw = barWidth
        let gap = barSpacing
        let maxH = maxHeight
        let ink = waveInk

        return Canvas { ctx, size in
            let midY = size.height / 2.0
            let boosted = pow(max(0.0, min(1.0, level)), 0.65)
            for index in 0..<count {
                let x = Double(index)
                let dist = abs(x - center) / max(1.0, center)
                // Gentle symmetrical acoustic bell envelope
                let envelope = 1.0 - 0.50 * dist * dist
                // Multi-harmonic liquid ripples traveling smoothly across the bar array
                let w1 = 0.5 + 0.5 * sin(phase * 7.8 - x * 0.62)
                let w2 = 0.5 + 0.5 * sin(phase * 11.4 + x * 0.94 + 1.1)
                let w3 = 0.5 + 0.5 * cos(phase * 4.6 - x * 0.38)
                let harmonic = w1 * 0.50 + w2 * 0.30 + w3 * 0.20

                // Subtle calm idle shimmer (0.10) when pausing between words; lush dynamic height when speaking
                let energy = max(0.09 * (0.45 + 0.55 * w3), boosted * (0.34 + 0.66 * harmonic)) * envelope
                let h = max(3.2, min(maxH, 3.2 + CGFloat(energy) * (maxH - 3.2)))
                let rect = CGRect(x: CGFloat(index) * (bw + gap), y: midY - h / 2.0, width: bw, height: h)
                let opacity = 0.60 + 0.40 * min(1.0, energy * 1.15)
                ctx.opacity = opacity
                ctx.fill(Path(roundedRect: rect, cornerRadius: bw / 2.0), with: ink)
            }
        }
    }

    private var staticCanvas: some View {
        let count = barCount
        let raw = Array(controller.levelHistory.suffix(count))
        let levels: [Float] = raw.count < count ? Array(repeating: 0, count: count - raw.count) + raw : raw
        let bw = barWidth
        let gap = barSpacing
        let maxH = maxHeight
        let ink = waveInk
        let denom = Double(max(1, count - 1))

        return Canvas { ctx, size in
            let midY = size.height / 2.0
            for index in 0..<count {
                let lvl = max(0, min(1, CGFloat(levels[index])))
                let h = 3.2 + pow(lvl, 0.62) * (maxH - 3.2)
                let rect = CGRect(x: CGFloat(index) * (bw + gap), y: midY - h / 2.0, width: bw, height: h)
                let opacity = 0.60 + 0.40 * (Double(index) / denom)
                ctx.opacity = opacity
                ctx.fill(Path(roundedRect: rect, cornerRadius: bw / 2.0), with: ink)
            }
        }
    }
}

private struct TranscribingWaveView: View {
    let reduceMotion: Bool
    let compact: Bool
    let wideCapsule: Bool

    private var barCount: Int {
        if wideCapsule {
            return compact ? 10 : 13
        }
        return compact ? 6 : 7
    }
    private var maxHeight: CGFloat { compact ? 14 : 18 }
    private var barWidth: CGFloat { wideCapsule ? (compact ? 2.5 : 2.8) : (compact ? 2.3 : 2.6) }
    private var barSpacing: CGFloat { wideCapsule ? (compact ? 2.8 : 3.2) : (compact ? 2.4 : 2.8) }
    private var totalWidth: CGFloat { CGFloat(barCount) * barWidth + CGFloat(max(0, barCount - 1)) * barSpacing }

    var body: some View {
        if reduceMotion {
            waveCanvas(phase: 1.2)
                .frame(width: totalWidth, height: maxHeight)
        } else {
            TimelineView(.animation) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                waveCanvas(phase: t * 6.4)
            }
            .frame(width: totalWidth, height: maxHeight)
        }
    }

    private func waveCanvas(phase: Double) -> some View {
        let count = barCount
        let center = Double(count - 1) / 2.0
        let bw = barWidth
        let gap = barSpacing
        let maxH = maxHeight

        return Canvas { ctx, size in
            let midY = size.height / 2.0
            for index in 0..<count {
                let x = Double(index)
                let dist = abs(x - center) / max(1.0, center)
                let envelope = 1.0 - 0.34 * dist * dist
                let primary = 0.5 + 0.5 * sin(phase - x * 0.65)
                let secondary = 0.5 + 0.5 * sin(phase * 1.45 - x * 1.05 + 0.8)
                let blend = (primary * 0.72 + secondary * 0.28) * envelope
                let h = 3.5 + CGFloat(blend) * (maxH - 3.5)

                let shimmer = pow(primary, 2.2)
                let barColor = Color(
                    red: (245.0 - shimmer * 124.0) / 255.0,
                    green: (245.0 - shimmer * 28.0) / 255.0,
                    blue: (247.0 + shimmer * 8.0) / 255.0
                )
                let rect = CGRect(x: CGFloat(index) * (bw + gap), y: midY - h / 2.0, width: bw, height: h)
                ctx.fill(Path(roundedRect: rect, cornerRadius: bw / 2.0), with: .color(barColor.opacity(0.45 + 0.55 * blend)))
            }
        }
    }
}

// MARK: - Pill View

struct CadencePillView: View {
    let controller: AppController
    let model: NotchPillModel
    let onHover: (Bool) -> Void
    var enablePointerSensor: Bool = true

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private var isCompactCopied: Bool {
        if case .notice(let message, let canCopy, let isWarning) = controller.phase {
            return message == "Copied" && !canCopy && !isWarning
        }
        return false
    }

    private var showsDrawer: Bool {
        guard model.phase == .expanded || model.hasNoticeDrawer else { return false }
        switch controller.phase {
        case .listening, .transcribing, .polishing:
            return model.phase == .expanded
        case .cancelRecovery:
            return true
        case .notice:
            return !isCompactCopied
        default:
            return false
        }
    }

    private var formattedElapsed: String {
        let total = max(0, controller.listeningElapsedSeconds)
        let hours = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }

    private func showsHandsFreeLock(_ handsFree: Bool) -> Bool {
        // Only show the lock badge when the user double-tapped to latch hands-free in Hold-to-talk mode;
        // in Tap-to-toggle mode, hands-free is the default so the lock icon is unnecessary noise.
        handsFree && controller.settings.triggerBehavior == .holdToTalk
    }

    private var showsLivePreview: Bool {
        guard model.hasLivePreview, !model.hasNoticeDrawer else { return false }
        if case .listening = controller.phase {
            return !controller.livePreviewText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return false
    }

    private var activeMicBadge: (name: String, symbol: String)? {
        guard model.phase != .tucked,
              case .listening = controller.phase,
              let name = controller.micBadgeDeviceName,
              !name.isEmpty else {
            return nil
        }
        return (name, controller.micBadgeSymbolName)
    }

    var body: some View {
        let g = model.geometry
        let phase = model.phase
        let showLive = showsLivePreview
        let size = g.size(for: phase, hasNoticeDrawer: model.hasNoticeDrawer, hasLivePreview: showLive)
        let ear = g.earRadius(for: phase)
        let radius = g.bottomRadius(for: phase, hasLivePreview: showLive)
        let shadowOpacity: Double = g.isFloatingCapsule ? 0.30 : ((phase == .expanded || showLive) ? 0.35 : 0)
        let badge = activeMicBadge
        let badgeTransition: AnyTransition = reduceMotion
            ? .opacity
            : .opacity
                .combined(with: .scale(scale: 0.92, anchor: g.isBottomAnchored ? .bottom : .top))
                .combined(with: .offset(y: g.isBottomAnchored ? 5 : -5))

        let pillBody = ZStack(alignment: .top) {
            if g.isFloatingCapsule {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(PillPalette.capsuleBlack)
                    .overlay(
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(PillPalette.capsuleStroke, lineWidth: 0.75)
                    )
            } else {
                NotchShape(topRadius: ear, bottomRadius: radius)
                    .fill(PillPalette.notchBlack)
            }

            VStack(spacing: 0) {
                if g.isBottomAnchored && showLive {
                    LivePreviewWordsStrip(
                        text: controller.livePreviewText,
                        batchStartIndex: controller.livePreviewBatchStartIndex,
                        onWordClick: { word in
                            controller.openTeachWordFromLivePreview(word: word)
                        }
                    )
                    .frame(height: g.livePreviewHeight)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 4)))

                    Rectangle()
                        .fill(Color.white.opacity(0.08))
                        .frame(height: 0.5)
                        .padding(.horizontal, 12)
                }

                topRow(geometry: g, bodyWidth: max(size.width, g.compactSize.width), isWide: showsDrawer || showLive)
                    .frame(width: g.isFloatingCapsule ? max(size.width, g.compactSize.width) : nil, height: g.compactSize.height)

                if !g.isBottomAnchored && showLive {
                    Rectangle()
                        .fill(Color.white.opacity(0.08))
                        .frame(height: 0.5)
                        .padding(.horizontal, 12)

                    LivePreviewWordsStrip(
                        text: controller.livePreviewText,
                        batchStartIndex: controller.livePreviewBatchStartIndex,
                        onWordClick: { word in
                            controller.openTeachWordFromLivePreview(word: word)
                        }
                    )
                    .frame(height: g.livePreviewHeight)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -4)))
                }

                if showsDrawer {
                    drawer
                        .frame(height: g.drawerHeight)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -6)))
                }
            }
            .padding(.horizontal, ear)
            .opacity(phase == .tucked ? 0 : model.contentOpacity)
        }
        .frame(width: size.width + ear * 2, height: size.height, alignment: .top)
        .overlay(alignment: .bottom) {
            if phase != .tucked,
               let start = controller.noticeCountdownStart,
               controller.noticeCountdownDuration > 0 {
                PillCountdownBar(
                    startDate: start,
                    duration: controller.noticeCountdownDuration,
                    reduceMotion: reduceMotion
                )
                .opacity(model.contentOpacity)
            }
        }
        .clipShape(
            g.isFloatingCapsule
                ? AnyShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                : AnyShape(NotchShape(topRadius: ear, bottomRadius: radius))
        )
        .scaleEffect(g.isFloatingCapsule && phase == .tucked ? 0.55 : 1.0)
        .opacity(g.isFloatingCapsule && phase == .tucked ? 0.0 : 1.0)
        .background {
            if enablePointerSensor {
                PointerSensor(onChange: onHover)
            }
        }
        .shadow(color: .black.opacity(phase == .tucked ? 0 : shadowOpacity), radius: 12, y: g.isBottomAnchored ? 4 : 5)

        let maxBadgeWidth: CGFloat = g.isFloatingCapsule
            ? max(116, g.compactSize.width - (g.isCompact ? 16 : 24))
            : min(192, max(136, g.compactSize.width - 28))

        VStack(spacing: 6) {
            if g.isBottomAnchored, let badge {
                MicDeviceBadgeView(
                    deviceName: badge.name,
                    symbolName: badge.symbol,
                    compact: g.isCompact,
                    maxWidth: maxBadgeWidth
                )
                .transition(badgeTransition)
            }

            pillBody

            if !g.isBottomAnchored, let badge {
                MicDeviceBadgeView(
                    deviceName: badge.name,
                    symbolName: badge.symbol,
                    compact: g.isCompact,
                    maxWidth: maxBadgeWidth
                )
                .transition(badgeTransition)
            }
        }
        .padding(.bottom, g.isBottomAnchored ? NotchGeometry.shadowPad : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: g.isBottomAnchored ? .bottom : .top)
        .animation(reduceMotion ? .easeOut(duration: 0.14) : .spring(response: 0.30, dampingFraction: 0.86), value: badge?.name)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private func topRow(geometry g: NotchGeometry, bodyWidth: CGFloat, isWide: Bool) -> some View {
        if g.hasNotch {
            let wingWidth = max(0, (bodyWidth - g.notchWidth) / 2)
            HStack(spacing: 0) {
                leftWing(geometry: g)
                    .padding(.leading, g.isCompact ? 12 : 14)
                    .frame(width: wingWidth, alignment: .leading)
                Color.clear.frame(width: min(g.notchWidth, bodyWidth))
                rightWing(geometry: g)
                    .padding(.trailing, g.isCompact ? 12 : 14)
                    .frame(width: wingWidth, alignment: .trailing)
            }
        } else if isWide {
            // Expanded notice / cancel recovery / live preview header spans cleanly edge-to-edge
            HStack(spacing: 10) {
                leftWing(geometry: g)
                Spacer(minLength: 8)
                rightWing(geometry: g)
            }
            .padding(.horizontal, 15)
        } else {
            // Sleek centered floating/bottom capsule: animation and timer/label sit snugly together with zero black gap!
            HStack(spacing: g.isCompact ? 9 : 12) {
                leftWing(geometry: g)
                rightWing(geometry: g)
            }
            .padding(.horizontal, g.isCompact ? 12 : 15)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    @ViewBuilder
    private func leftWing(geometry g: NotchGeometry) -> some View {
        let wideCapsule = !g.hasNotch
        switch controller.phase {
        case .listening(let handsFree):
            let lockActive = showsHandsFreeLock(handsFree)
            let barCount: Int = wideCapsule ? (g.isCompact ? 14 : 18) : (g.isCompact ? 8 : 11)
            let maxH: CGFloat = g.isCompact ? 14 : 18
            ListeningWaveView(
                controller: controller,
                handsFree: lockActive,
                barCount: barCount,
                maxHeight: maxH,
                wideCapsule: wideCapsule,
                reduceMotion: reduceMotion,
                isStaticPreview: !enablePointerSensor
            )

        case .transcribing, .polishing:
            TranscribingWaveView(reduceMotion: reduceMotion, compact: g.isCompact, wideCapsule: wideCapsule)

        case .cancelRecovery:
            Image(systemName: "arrow.uturn.backward")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(PillPalette.voiceWhite)

        case .notice(let message, let canCopy, let isWarning):
            if message == "Copied" && !canCopy && !isWarning {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PillPalette.voiceWhite)
            } else if canCopy && !isWarning {
                Image(systemName: "doc.on.clipboard")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PillPalette.glacier)
            } else if isWarning {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PillPalette.caution)
            } else {
                Image(systemName: "tray.and.arrow.down.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PillPalette.voiceWhite)
            }

        case .idle:
            EmptyView()
        }
    }

    @ViewBuilder
    private func rightWing(geometry g: NotchGeometry) -> some View {
        switch controller.phase {
        case .listening(let handsFree):
            let lockActive = showsHandsFreeLock(handsFree)
            if !g.hasNotch {
                // Floating / bottom capsule (Standard & Compact): clean right-aligned timer with room for long sessions
                HStack(spacing: 4) {
                    if lockActive {
                        Image(systemName: "lock.fill")
                            .font(.system(size: g.isCompact ? 8.5 : 9, weight: .semibold))
                            .foregroundStyle(PillPalette.glacier)
                    }
                    Text(formattedElapsed)
                        .font(.system(size: g.isCompact ? 11.5 : 12.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(PillPalette.voiceWhite.opacity(0.92))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            } else if g.isCompact {
                HStack(spacing: 4) {
                    if lockActive {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(PillPalette.glacier)
                    }
                    Text(formattedElapsed)
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(PillPalette.voiceWhite.opacity(0.92))
                        .lineLimit(1)
                }
            } else {
                // Standard notch mode: show timer cleanly beside label on the right wing
                HStack(spacing: 5) {
                    Text(formattedElapsed)
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(PillPalette.voiceWhite.opacity(0.58))
                    if lockActive {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(PillPalette.glacier)
                        Text("Hands-free")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(PillPalette.voiceWhite.opacity(0.92))
                            .lineLimit(1)
                    } else {
                        Text("Listening")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(PillPalette.voiceWhite.opacity(0.92))
                            .lineLimit(1)
                    }
                }
            }

        case .transcribing:
            Text("Transcribing")
                .font(.system(size: g.isCompact ? 11.5 : 12, weight: .semibold, design: .rounded))
                .foregroundStyle(PillPalette.voiceWhite.opacity(0.92))
                .lineLimit(1)

        case .polishing:
            Text("Rewriting")
                .font(.system(size: g.isCompact ? 11.5 : 12, weight: .semibold, design: .rounded))
                .foregroundStyle(PillPalette.voiceWhite.opacity(0.92))
                .lineLimit(1)

        case .cancelRecovery:
            HStack(spacing: 5) {
                Text("Canceled")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(PillPalette.voiceWhite.opacity(0.92))
                    .lineLimit(1)
                if controller.cancelRecoverySecondsLeft > 0 {
                    Text("\(controller.cancelRecoverySecondsLeft)s")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(PillPalette.voiceWhite.opacity(0.55))
                }
            }

        case .notice(let message, let canCopy, let isWarning):
            if message == "Copied" && !canCopy && !isWarning {
                Text("Copied")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(PillPalette.voiceWhite.opacity(0.92))
                    .lineLimit(1)
            } else if canCopy {
                HStack(spacing: 6) {
                    Text(isWarning ? "Not pasted" : "Transcript saved")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(PillPalette.voiceWhite.opacity(0.92))
                        .lineLimit(1)
                    if controller.noticeCountdownSecondsLeft > 0 {
                        Text("\(controller.noticeCountdownSecondsLeft)s")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(PillPalette.glacier)
                    }
                }
            } else if isWarning {
                EmptyView()
            } else {
                Text("Saved")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(PillPalette.voiceWhite.opacity(0.92))
                    .lineLimit(1)
            }

        case .idle:
            EmptyView()
        }
    }

    @ViewBuilder
    private var drawer: some View {
        switch controller.phase {
        case .listening(let handsFree):
            HStack(spacing: 8) {
                if handsFree {
                    pillButton("Stop", symbol: "stop.fill", fill: PillPalette.glacier, foreground: .black) {
                        controller.stopHandsFreeFromPill()
                    }
                }
                pillButton("Cancel", symbol: "xmark", fill: PillPalette.voiceWhite.opacity(0.14), foreground: PillPalette.voiceWhite) {
                    controller.cancelActiveDictation()
                }
            }
            .padding(.bottom, 6)

        case .transcribing, .polishing:
            HStack(spacing: 8) {
                pillButton("Cancel", symbol: "xmark", fill: PillPalette.voiceWhite.opacity(0.14), foreground: PillPalette.voiceWhite) {
                    controller.cancelActiveDictation()
                }
            }
            .padding(.bottom, 6)

        case .cancelRecovery:
            HStack(spacing: 8) {
                Text("Keep this dictation?")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PillPalette.voiceWhite.opacity(0.88))
                    .lineLimit(1)
                Spacer(minLength: 4)
                pillButton("Undo", symbol: "arrow.uturn.backward", fill: PillPalette.glacier, foreground: .black) {
                    controller.undoCanceledDictation()
                }
                pillButton("Copy", symbol: "doc.on.doc", fill: PillPalette.voiceWhite.opacity(0.16), foreground: PillPalette.voiceWhite) {
                    controller.copyCanceledDictation()
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 9)

        case .notice(let message, let canCopy, _):
            HStack(spacing: 8) {
                Text(message)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(PillPalette.voiceWhite.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(message)
                if canCopy {
                    Spacer(minLength: 4)
                    pillButton("Copy", symbol: "doc.on.doc", fill: PillPalette.glacier, foreground: .black) {
                        controller.copyLastDictation()
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, canCopy ? 9 : 6)

        default:
            EmptyView()
        }
    }

    private func pillButton(
        _ title: String,
        symbol: String,
        fill: Color,
        foreground: Color,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(foreground)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(fill, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct PointerSensor: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> SensorView {
        let v = SensorView()
        v.onChange = onChange
        return v
    }

    func updateNSView(_ nsView: SensorView, context: Context) {
        nsView.onChange = onChange
    }

    final class SensorView: NSView {
        var onChange: ((Bool) -> Void)?
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            for area in trackingAreas { removeTrackingArea(area) }
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        }
        override func mouseEntered(with event: NSEvent) { onChange?(true) }
        override func mouseExited(with event: NSEvent) { onChange?(false) }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

// MARK: - Live Preview Clickable Words Strip (Pill)

private struct LivePreviewWordItem: Identifiable {
    let id: Int
    let display: String
    let cleanSpoken: String
    let isLatestBatch: Bool
}

private struct LivePreviewWordsStrip: View {
    let text: String
    let batchStartIndex: Int
    let onWordClick: (String) -> Void

    private var visibleWords: (prefixEllipsis: Bool, items: [LivePreviewWordItem]) {
        let rawTokens = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let maxTailWords = 15
        let truncated = rawTokens.count > maxTailWords
        let slice = truncated ? Array(rawTokens.suffix(maxTailWords)) : rawTokens
        let startOffset = rawTokens.count - slice.count
        let clampedBatchStart = max(0, min(batchStartIndex, max(0, rawTokens.count - 1)))
        let trimChars = CharacterSet(charactersIn: ".,!?;:\"'()[]{}“”‘’—-")
        let items = slice.enumerated().map { idx, tok in
            let cleaned = tok.trimmingCharacters(in: trimChars)
            let globalIdx = startOffset + idx
            return LivePreviewWordItem(
                id: idx,
                display: tok,
                cleanSpoken: cleaned.isEmpty ? tok : cleaned,
                isLatestBatch: globalIdx >= clampedBatchStart
            )
        }
        return (truncated, items)
    }

    var body: some View {
        let parsed = visibleWords
        HStack(alignment: .center, spacing: 0) {
            PillWordFlowLayout(horizontalSpacing: 1, verticalSpacing: 2, maxLines: 2) {
                if parsed.prefixEllipsis {
                    Text("…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(PillPalette.voiceWhite.opacity(0.32))
                        .padding(.horizontal, 2)
                }
                ForEach(parsed.items) { item in
                    LivePreviewWordChip(item: item) {
                        onWordClick(item.cleanSpoken)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 6)
    }
}

private struct LivePreviewWordChip: View {
    let item: LivePreviewWordItem
    let action: () -> Void
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Text(item.display)
                .font(.system(size: 12.5, weight: item.isLatestBatch ? .semibold : .regular))
                .foregroundStyle(
                    isHovered
                        ? Color.white
                        : (item.isLatestBatch ? Color.white : PillPalette.voiceWhite.opacity(0.70))
                )
                .padding(.horizontal, 2)
                .padding(.vertical, 1.5)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isHovered ? PillPalette.glacier.opacity(0.24) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Click to teach “\(item.cleanSpoken)” to your Dictionary")
    }
}

/// Compact wrapping flow layout capped cleanly to `maxLines` so the pill stays sleek and never covers the screen.
private struct PillWordFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 3
    var verticalSpacing: CGFloat = 3
    var maxLines: Int = 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 360
        let lines = computeLines(maxWidth: maxWidth, subviews: subviews)
        let totalHeight = lines.reduce(CGFloat(0)) { acc, line in
            acc + line.height
        } + CGFloat(max(0, lines.count - 1)) * verticalSpacing
        return CGSize(width: maxWidth, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let lines = computeLines(maxWidth: bounds.width, subviews: subviews)
        let visibleLines = Array(lines.suffix(maxLines))
        var placedIndices = Set<Int>()
        var y = bounds.minY
        for line in visibleLines {
            var x = bounds.minX
            for item in line.items {
                let sz = item.size
                subviews[item.index].place(
                    at: CGPoint(x: x, y: y + (line.height - sz.height) / 2),
                    proposal: ProposedViewSize(sz)
                )
                placedIndices.insert(item.index)
                x += sz.width + horizontalSpacing
            }
            y += line.height + verticalSpacing
        }
        for idx in subviews.indices where !placedIndices.contains(idx) {
            subviews[idx].place(at: CGPoint(x: -10_000, y: -10_000), proposal: .zero)
        }
    }

    private struct LineItem {
        let index: Int
        let size: CGSize
    }

    private struct Line {
        var items: [LineItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func computeLines(maxWidth: CGFloat, subviews: Subviews) -> [Line] {
        var lines: [Line] = []
        var current = Line()
        for (idx, sub) in subviews.enumerated() {
            let sz = sub.sizeThatFits(.unspecified)
            let needed = current.items.isEmpty ? sz.width : (current.width + horizontalSpacing + sz.width)
            if !current.items.isEmpty && needed > maxWidth {
                lines.append(current)
                current = Line(items: [LineItem(index: idx, size: sz)], width: sz.width, height: sz.height)
            } else {
                current.items.append(LineItem(index: idx, size: sz))
                current.width = needed
                current.height = max(current.height, sz.height)
            }
        }
        if !current.items.isEmpty {
            lines.append(current)
        }
        return lines
    }
}

// MARK: - Lightweight Floating "Teach Word" Mini-Panel (Opened Only When Clicking a Word in Live Preview)

@MainActor
final class TeachWordFloatingPanelController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private weak var priorApp: NSRunningApplication?

    func present(
        spokenWord: String,
        existingReplacement: String?,
        anchorCocoaRect: NSRect?,
        onSave: @escaping @MainActor (String, String) -> Void
    ) {
        dismiss(restorePriorApp: false)

        let frontApp = NSWorkspace.shared.frontmostApplication
        if frontApp?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            priorApp = frontApp
        }

        let panelSize = NSSize(width: 318, height: 158)
        let origin = computeOrigin(panelSize: panelSize, anchor: anchorCocoaRect)
        let p = NSPanel(
            contentRect: NSRect(origin: origin, size: panelSize),
            styleMask: [.titled, .closable, .fullSizeContentView, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        p.title = "Teach Dictionary"
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.standardWindowButton(.closeButton)?.isHidden = true
        p.standardWindowButton(.miniaturizeButton)?.isHidden = true
        p.standardWindowButton(.zoomButton)?.isHidden = true
        p.isFloatingPanel = true
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3)
        p.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.delegate = self

        let view = TeachWordMiniPanelView(
            initialSpoken: spokenWord,
            initialReplacement: existingReplacement ?? spokenWord,
            onSave: { [weak self] spoken, replacement in
                onSave(spoken, replacement)
                self?.dismiss(restorePriorApp: true)
            },
            onCancel: { [weak self] in
                self?.dismiss(restorePriorApp: true)
            }
        )
        p.contentViewController = NSHostingController(rootView: view)
        self.panel = p

        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
    }

    func dismiss(restorePriorApp: Bool) {
        let appToRestore = restorePriorApp ? priorApp : nil
        priorApp = nil
        if let p = panel {
            p.delegate = nil
            panel = nil
            p.orderOut(nil)
            p.close()
        }
        if let appToRestore, !appToRestore.isTerminated {
            appToRestore.activate()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if (notification.object as? NSPanel) === panel {
            dismiss(restorePriorApp: false)
        }
    }

    private func computeOrigin(panelSize: NSSize, anchor: NSRect?) -> NSPoint {
        let screen = NSScreen.screens.first(where: {
            if let a = anchor { return $0.frame.intersects(a) }
            return NSMouseInRect(NSEvent.mouseLocation, $0.frame, false)
        }) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        guard let anchor else {
            return NSPoint(x: visible.midX - panelSize.width / 2, y: visible.midY - panelSize.height / 2)
        }
        var x = anchor.midX - panelSize.width / 2
        x = max(visible.minX + 12, min(x, visible.maxX - panelSize.width - 12))
        // Place cleanly above the pill when near bottom of screen, or below the pill when near top
        var y: CGFloat
        if anchor.midY < visible.midY {
            y = anchor.maxY + 12
        } else {
            y = anchor.minY - panelSize.height - 12
        }
        y = max(visible.minY + 12, min(y, visible.maxY - panelSize.height - 12))
        return NSPoint(x: x.rounded(), y: y.rounded())
    }
}

private struct TeachWordMiniPanelView: View {
    @State private var spoken: String
    @State private var replacement: String
    let onSave: (String, String) -> Void
    let onCancel: () -> Void
    @FocusState private var replacementFocused: Bool

    init(
        initialSpoken: String,
        initialReplacement: String,
        onSave: @escaping (String, String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        _spoken = State(initialValue: initialSpoken)
        _replacement = State(initialValue: initialReplacement)
        self.onSave = onSave
        self.onCancel = onCancel
    }

    private var canSave: Bool {
        !spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Teach Scribe a word", systemImage: "book.closed")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("Heard")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 56, alignment: .trailing)
                    TextField("When I say…", text: $spoken)
                        .textFieldStyle(.roundedBorder)
                }

                HStack(spacing: 8) {
                    Text("Write as")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 56, alignment: .trailing)
                    TextField("Exact spelling…", text: $replacement)
                        .textFieldStyle(.roundedBorder)
                        .focused($replacementFocused)
                        .onSubmit {
                            if canSave { onSave(spoken, replacement) }
                        }
                }
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .controlSize(.small)
                Button("Save") {
                    onSave(spoken, replacement)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canSave)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 318, height: 158)
        .onAppear {
            DispatchQueue.main.async {
                replacementFocused = true
            }
        }
    }
}

/// Transient dark-frosted micro-capsule floating above (or below notch) the main pill for ~1.8s when recording starts,
/// sized sleeker and narrower than the active pill so it feels subordinate and crisp.
private struct MicDeviceBadgeView: View {
    let deviceName: String
    let symbolName: String
    let compact: Bool
    let maxWidth: CGFloat

    var body: some View {
        HStack(spacing: 4.5) {
            Image(systemName: symbolName)
                .font(.system(size: compact ? 9.5 : 10, weight: .semibold))
                .foregroundStyle(PillPalette.glacier)
            Text(deviceName)
                .font(.system(size: compact ? 10 : 10.5, weight: .medium, design: .rounded))
                .foregroundStyle(PillPalette.voiceWhite.opacity(0.90))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 3.5)
        .background(PillPalette.capsuleBlack, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(PillPalette.capsuleStroke, lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.24), radius: 6, y: 2)
        .frame(maxWidth: maxWidth)
        .allowsHitTesting(false)
    }
}

/// Smooth full-width 7-second countdown bar anchored flush along the bottom edge of the pill.
private struct PillCountdownBar: View {
    let startDate: Date
    let duration: Double
    let reduceMotion: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 0.25 : nil)) { timeline in
            let elapsed = max(0, timeline.date.timeIntervalSince(startDate))
            let remainingFraction = max(0, min(1, 1.0 - (elapsed / max(0.1, duration))))
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(Color.white.opacity(0.14))
                    Rectangle()
                        .fill(PillPalette.glacier)
                        .frame(width: geo.size.width * remainingFraction)
                }
            }
            .frame(height: 3.5)
        }
        .allowsHitTesting(false)
    }
}
