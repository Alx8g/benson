import AppKit
import Combine
import QuartzCore
import SwiftUI

/// Non-activating floating panel that accepts clicks ONLY on the compact Skydive-style
/// "Working [■]" pill (never steals keyboard focus from the user's active app).
private final class StatusPillPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Observable visibility gate so hidden `.repeatForever` animations and active glass backdrop compositing
/// pause cleanly at 0% idle GPU/CPU while preserving 0 ms show readiness and identical visuals when visible.
@MainActor
private final class StatusPillVisibilityState: ObservableObject {
    @Published var isVisible: Bool = false
}

/// Skydive-inspired top-center floating status widget:
/// - Luminous organic blue glass orb with directional cursor emblem inside
/// - C16a: Frosted dark single-line narrating pill ("Listening", "Opening YouTube", "Clicking Export", "Recording in 5…") + white circular `[■]` stop button
/// - C10: Interactive Guide Mode `Step k/N` + `Next` / `Done` buttons
/// - C11a: Confirm popover with `reason`, `commandPreview`, `Confirm`, `Allow this session`, and `Cancel`
/// - C11b: Brief 4s `↩ Undo` chip on completion when reversible steps ran
/// - C13: Clickable Background Browser Mini-PiP preview tucked cleanly beneath the pill
/// - C17a: Live Stealth on Screen Share (`panel.sharingType = .none / .readOnly`)
@MainActor
public final class StatusPillController {
    public static let shared = StatusPillController()

    private var panel: StatusPillPanel?
    private let visibilityState = StatusPillVisibilityState()
    private var cancellables: Set<AnyCancellable> = []
    private var spaceObserver: NSObjectProtocol?
    private var hideDebounceTask: Task<Void, Never>?
    private var isTemporarilyDodged: Bool = false
    private let panelWidth: CGFloat = 340

    private init() {}

    public func start(appState: AppState) {
        cancellables.removeAll()
        appState.$phase
            .combineLatest(appState.$pendingConfirmation, appState.$canUndoLastTask, appState.$backgroundPiPThumbnail)
            .combineLatest(appState.$isScreenRecording, appState.$screenRecordingCountdown)
            .combineLatest(GuideModeController.shared.$activeSteps)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in
                self?.sync(appState: appState)
            }
            .store(in: &cancellables)

        // C17a: Live Stealth on Screen Share sharingType toggle
        appState.$stealthOnScreenShare
            .receive(on: RunLoop.main)
            .sink { [weak self] stealth in
                self?.panel?.sharingType = stealth ? .none : .readOnly
            }
            .store(in: &cancellables)

        if spaceObserver == nil {
            spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let panel = self.panel, self.isActiveState(appState: appState) else { return }
                    panel.orderFrontRegardless()
                }
            }
        }
        // Pre-warm the hidden NSPanel + SwiftUI host so waking via "Jarvis" shows with 0 ms layout lag!
        ensurePanelCreated(appState: appState)
    }

    /// Synchronously show/update the orb on the current MainActor turn (0 ms delay on wake word).
    public func syncNow(appState: AppState = .shared) {
        sync(appState: appState)
    }

    /// Global macOS top-left rect of the visible Status Pill panel (nil when hidden).
    public var visibleCGFrame: CGRect? {
        guard let panel, panel.isVisible, let primaryH = NSScreen.screens.first?.frame.height else { return nil }
        let f = panel.frame
        return CGRect(x: f.origin.x, y: primaryH - f.origin.y - f.height, width: f.width, height: f.height)
    }

    /// True if a global macOS top-left point intersects the currently visible Status Pill panel.
    public func overlapsGlobalPoint(_ pt: CGPoint, padding: CGFloat = 16) -> Bool {
        guard let rect = visibleCGFrame else { return false }
        return rect.insetBy(dx: -padding, dy: -padding).contains(pt)
    }

    /// Briefly yields the floating Status Pill panel during a hit-test / click / drag targeting the top-center
    /// area (such as Brave/X/YouTube URL & Search bars or browser tab close buttons) so it NEVER blocks clicks or trips SafetyGate!
    public func withTemporaryDodge<T>(for point: CGPoint, _ body: @MainActor () async -> T) async -> T {
        guard AppState.shared.pendingConfirmation == nil,
              overlapsGlobalPoint(point, padding: 36),
              let panel, panel.isVisible else {
            return await body()
        }
        isTemporarilyDodged = true
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
        CATransaction.flush()
        try? await Task.sleep(nanoseconds: 25_000_000)
        defer {
            self.isTemporarilyDodged = false
            panel.ignoresMouseEvents = false
            if self.isActiveState(appState: AppState.shared) {
                panel.orderFrontRegardless()
            }
        }
        return await body()
    }

    public func hide() {
        hideDebounceTask?.cancel()
        hideDebounceTask = nil
        isTemporarilyDodged = false
        visibilityState.isVisible = false
        panel?.orderOut(nil)
    }

    private func isActiveState(appState: AppState) -> Bool {
        appState.phase == .listening
            || appState.phase == .thinking
            || appState.phase == .acting
            || appState.phase == .confirming
            || appState.pendingConfirmation != nil
            || appState.isScreenRecording
            || (appState.screenRecordingCountdown ?? 0) > 0
            || appState.canUndoLastTask
            || GuideModeController.shared.isActive
    }

    private func desiredPanelHeight(for appState: AppState) -> CGFloat {
        if appState.pendingConfirmation != nil {
            return 225
        }
        if appState.backgroundPiPThumbnail != nil {
            return 250
        }
        if GuideModeController.shared.isActive {
            return 146
        }
        let isUndoChipOnly = appState.canUndoLastTask
            && appState.phase == .sleeping
            && !appState.isScreenRecording
            && (appState.screenRecordingCountdown ?? 0) == 0
        if isUndoChipOnly {
            return 52
        }
        return 92
    }

    private func sync(appState: AppState) {
        let shouldShow = isActiveState(appState: appState)
        guard shouldShow else {
            // Smooth 220 ms hide debounce prevents brief phase handoffs from blinking the status pill off mid-task!
            hideDebounceTask?.cancel()
            hideDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 220_000_000)
                guard !Task.isCancelled, let self else { return }
                if !self.isActiveState(appState: appState) {
                    self.visibilityState.isVisible = false
                    self.panel?.orderOut(nil)
                }
            }
            return
        }

        hideDebounceTask?.cancel()
        hideDebounceTask = nil

        // Pin to primary display so activating an app on a secondary monitor never teleports/hides the status pill mid-task
        let screen = NSScreen.screens.first ?? NSScreen.main
        guard let screen else { return }

        let targetHeight = desiredPanelHeight(for: appState)
        let notchTop = max(screen.safeAreaInsets.top, 24)
        let originX = screen.frame.midX - panelWidth / 2.0
        let originY = screen.frame.maxY - notchTop - targetHeight - 2
        let frame = NSRect(x: originX, y: originY, width: panelWidth, height: targetHeight)

        let existing = ensurePanelCreated(appState: appState, initialFrame: frame)
        existing.sharingType = appState.stealthOnScreenShare ? .none : .readOnly
        if !visibilityState.isVisible {
            visibilityState.isVisible = true
        }
        if existing.frame != frame {
            existing.setFrame(frame, display: true)
        }
        if !existing.isVisible && !isTemporarilyDodged {
            existing.orderFrontRegardless()
        }
    }

    @discardableResult
    private func ensurePanelCreated(appState: AppState, initialFrame: NSRect? = nil) -> StatusPillPanel {
        if let existing = panel { return existing }
        let defaultHeight: CGFloat = 92
        let frame: NSRect
        if let initialFrame {
            frame = initialFrame
        } else if let screen = NSScreen.screens.first ?? NSScreen.main {
            let notchTop = max(screen.safeAreaInsets.top, 24)
            frame = NSRect(
                x: screen.frame.midX - panelWidth / 2.0,
                y: screen.frame.maxY - notchTop - defaultHeight - 2,
                width: panelWidth,
                height: defaultHeight
            )
        } else {
            frame = NSRect(x: 0, y: 0, width: panelWidth, height: defaultHeight)
        }

        let p = StatusPillPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        p.sharingType = appState.stealthOnScreenShare ? .none : .readOnly
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.isReleasedWhenClosed = false

        let host = NSHostingView(
            rootView: SkydiveStatusWidgetView(
                appState: appState,
                visibility: visibilityState,
                guideController: GuideModeController.shared
            )
        )
        host.frame = NSRect(origin: .zero, size: frame.size)
        host.autoresizingMask = [.width, .height]
        p.contentView = host
        self.panel = p
        return p
    }
}

// MARK: - Frosted Dark Glass Backdrop

private struct DarkGlassPillBackdrop: NSViewRepresentable {
    var cornerRadius: CGFloat = 20
    var isActive: Bool = true

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.appearance = NSAppearance(named: .darkAqua)
        v.blendingMode = .behindWindow
        v.state = isActive ? .active : .inactive
        v.wantsLayer = true
        v.layer?.cornerRadius = cornerRadius
        v.layer?.masksToBounds = true
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.state = isActive ? .active : .inactive
        nsView.layer?.cornerRadius = cornerRadius
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSVisualEffectView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }
}

// MARK: - Skydive-Inspired Organic Orb + Narrating Dark Pill + Mini-PiP + Confirm + Undo

private struct SkydiveStatusWidgetView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var visibility: StatusPillVisibilityState
    @ObservedObject var guideController: GuideModeController
    @State private var orbitAngle: Double = 0
    @State private var breatheScale: CGFloat = 1.0
    @State private var isHoveringStop: Bool = false

    private var isUndoChipOnly: Bool {
        appState.canUndoLastTask
            && appState.phase == .sleeping
            && appState.pendingConfirmation == nil
            && !appState.isScreenRecording
            && (appState.screenRecordingCountdown ?? 0) == 0
            && !guideController.isActive
    }

    private var statusTitle: String {
        if let cd = appState.screenRecordingCountdown, cd > 0 {
            return "Recording in \(cd)…"
        }
        if appState.isScreenRecording && (appState.phase == .sleeping || appState.liveStatusText.isEmpty) {
            return "Recording"
        }
        switch appState.phase {
        case .listening:
            let live = appState.liveStatusText.trimmingCharacters(in: .whitespacesAndNewlines)
            return live.isEmpty ? "Listening" : live
        case .thinking:
            let live = appState.liveStatusText.trimmingCharacters(in: .whitespacesAndNewlines)
            return live.isEmpty ? "Thinking" : live
        case .acting:
            let live = appState.liveStatusText.trimmingCharacters(in: .whitespacesAndNewlines)
            return live.isEmpty ? "Working" : live
        case .confirming:
            return "Confirm action"
        case .error:
            return "Error"
        case .sleeping:
            if guideController.isActive {
                return "Guide \(guideController.stepProgressLabel)"
            }
            return "Working"
        }
    }

    private var orbColors: (outer: Color, core: Color, rim: Color) {
        if appState.isScreenRecording || (appState.screenRecordingCountdown ?? 0) > 0 {
            return (
                Color(red: 1.0, green: 0.36, blue: 0.38),
                Color(red: 0.90, green: 0.16, blue: 0.22),
                Color(red: 1.0, green: 0.80, blue: 0.82)
            )
        }
        switch appState.phase {
        case .listening:
            return (
                Color(red: 0.36, green: 0.78, blue: 1.0),
                Color(red: 0.16, green: 0.56, blue: 0.98),
                Color(red: 0.78, green: 0.94, blue: 1.0)
            )
        case .thinking:
            return (
                Color(red: 0.48, green: 0.70, blue: 1.0),
                Color(red: 0.34, green: 0.52, blue: 0.98),
                Color(red: 0.84, green: 0.90, blue: 1.0)
            )
        case .acting:
            return (
                Color(red: 0.34, green: 0.76, blue: 1.0),
                Color(red: 0.14, green: 0.54, blue: 0.98),
                Color(red: 0.80, green: 0.95, blue: 1.0)
            )
        case .confirming:
            return (
                Color(red: 1.0, green: 0.72, blue: 0.32),
                Color(red: 0.95, green: 0.52, blue: 0.14),
                Color(red: 1.0, green: 0.92, blue: 0.76)
            )
        default:
            return (
                Color(red: 0.40, green: 0.76, blue: 1.0),
                Color(red: 0.20, green: 0.55, blue: 0.96),
                Color(red: 0.82, green: 0.94, blue: 1.0)
            )
        }
    }

    var body: some View {
        VStack(spacing: 3) {
            if isUndoChipOnly {
                undoChip
            } else {
                // 1. Luminous Organic Frosted-Blue Orb with crisp pointer glyph inside
                ZStack {
                    Circle()
                        .fill(orbColors.outer.opacity(0.38))
                        .frame(width: 48, height: 48)
                        .blur(radius: 8)

                    ZStack {
                        ForEach(0..<5, id: \.self) { i in
                            let angle = Double(i) * (360.0 / 5.0) + orbitAngle
                            let rad = angle * .pi / 180.0
                            Circle()
                                .fill(
                                    RadialGradient(
                                        colors: [orbColors.rim.opacity(0.92), orbColors.outer.opacity(0.88), orbColors.core.opacity(0.75)],
                                        center: .center,
                                        startRadius: 2,
                                        endRadius: 17
                                    )
                                )
                                .frame(width: 24, height: 24)
                                .offset(x: CGFloat(cos(rad)) * 6.5, y: CGFloat(sin(rad)) * 6.5)
                        }
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [orbColors.rim.opacity(0.95), orbColors.outer.opacity(0.92), orbColors.core],
                                    center: .topLeading,
                                    startRadius: 3,
                                    endRadius: 22
                                )
                            )
                            .frame(width: 30, height: 30)
                    }
                    .scaleEffect(breatheScale)
                    .shadow(color: orbColors.core.opacity(0.35), radius: 9, y: 3)

                    OrbPointerEmblem(isListening: appState.phase == .listening)
                        .frame(width: 14, height: 14)
                        .shadow(color: Color.white.opacity(0.45), radius: 2, y: 0.5)
                }
                .frame(width: 48, height: 42)

                // 2. Frosted dark narrating single-line pill, Guide Mode bar, or Confirm popover
                if let pending = appState.pendingConfirmation {
                    confirmPill(pending)
                } else if guideController.isActive && appState.phase == .sleeping {
                    guideModePill
                } else {
                    statusPill
                }

                // 3. C13: Clickable Background Browser Mini-PiP tucked cleanly beneath the pill
                if appState.pendingConfirmation == nil,
                   let thumbData = appState.backgroundPiPThumbnail,
                   let nsImage = NSImage(data: thumbData) {
                    backgroundPiPCard(image: nsImage, title: appState.backgroundPiPTabTitle, tabID: appState.backgroundPiPTabID)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            syncAnimations(active: visibility.isVisible && !isUndoChipOnly)
        }
        .onChange(of: visibility.isVisible) { _, isVisible in
            syncAnimations(active: isVisible && !isUndoChipOnly)
        }
        .onChange(of: isUndoChipOnly) { _, undoOnly in
            syncAnimations(active: visibility.isVisible && !undoOnly)
        }
    }

    private func syncAnimations(active: Bool) {
        if active {
            var resetTx = Transaction(animation: nil)
            resetTx.disablesAnimations = true
            withTransaction(resetTx) {
                orbitAngle = 0
                breatheScale = 1.0
            }
            withAnimation(.linear(duration: 9.0).repeatForever(autoreverses: false)) {
                orbitAngle = 360
            }
            withAnimation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true)) {
                breatheScale = 1.06
            }
        } else {
            var stopTx = Transaction(animation: nil)
            stopTx.disablesAnimations = true
            withTransaction(stopTx) {
                orbitAngle = 0
                breatheScale = 1.0
            }
        }
    }

    private var statusPill: some View {
        let isRecActive = appState.isScreenRecording || (appState.screenRecordingCountdown ?? 0) > 0
        return HStack(spacing: 8) {
            if isRecActive {
                Circle()
                    .fill(Color(red: 1.0, green: 0.30, blue: 0.30))
                    .frame(width: 7, height: 7)
            }

            Text(statusTitle)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color.white)
                .lineLimit(1)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                if isRecActive && !JarvisOrchestrator.shared.hasRunningTask {
                    Task { await ScreenRecorderEngine.shared.stopRecording() }
                } else {
                    JarvisOrchestrator.shared.emergencyStop(reason: "Stopped via status pill.")
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(isHoveringStop ? Color.white : Color.white.opacity(0.94))
                        .frame(width: 19, height: 19)
                    RoundedRectangle(cornerRadius: 2.0, style: .continuous)
                        .fill(Color(red: 0.08, green: 0.09, blue: 0.12))
                        .frame(width: 7, height: 7)
                }
            }
            .buttonStyle(.plain)
            .onHover { hovering in isHoveringStop = hovering }
            .help(isRecActive ? "Stop screen recording" : "Stop Benson immediately")
        }
        .padding(.leading, 11)
        .padding(.trailing, 5.5)
        .padding(.vertical, 4.5)
        .background(
            Capsule()
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
                .overlay(
                    Capsule()
                        .fill(Color(red: 0.07, green: 0.08, blue: 0.11).opacity(0.84))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
                )
        )
        .shadow(color: Color.black.opacity(0.28), radius: 12, y: 4)
        .frame(maxWidth: 240)
    }

    private var guideModePill: some View {
        HStack(spacing: 8) {
            Text("Step \(guideController.stepProgressLabel)")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color(red: 0.39, green: 0.70, blue: 1.0))

            Button {
                guideController.advanceStep()
            } label: {
                Text("Next")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.black)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3.5)
                    .background(Color.white, in: Capsule())
            }
            .buttonStyle(.plain)

            Button {
                guideController.stop(completed: false)
            } label: {
                Text("Done")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.86))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3.5)
                    .background(Color.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background {
            ZStack {
                DarkGlassPillBackdrop(cornerRadius: 18, isActive: visibility.isVisible)
                Capsule()
                    .fill(Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.88))
                Capsule()
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
            }
        }
        .shadow(color: Color.black.opacity(0.28), radius: 14, y: 5)
    }

    private var undoChip: some View {
        Button {
            JarvisOrchestrator.shared.undoLastTask()
        } label: {
            HStack(spacing: 6) {
                Text("↩ Undo")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white)
                if !appState.lastTaskUndoSummary.isEmpty {
                    Text("·")
                        .foregroundStyle(Color.white.opacity(0.45))
                    Text(appState.lastTaskUndoSummary)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.72))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.black))
            .shadow(color: Color.black.opacity(0.32), radius: 12, y: 4)
            .frame(maxWidth: 280)
        }
        .buttonStyle(.plain)
        .help("Rewind Benson's last reversible actions")
    }

    private func backgroundPiPCard(image: NSImage, title: String, tabID: String?) -> some View {
        Button {
            if let tabID {
                let port = AppState.shared.cdpPort
                Task {
                    await SystemToolsEngine.shared.cdpFocusTab(port: port, tabID: tabID)
                }
            }
        } label: {
            VStack(spacing: 0) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color(red: 0.36, green: 0.88, blue: 0.54))
                        .frame(width: 6, height: 6)
                    Text(title.isEmpty ? "Background Tab" : title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer()
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.6))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.black)

                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 192, height: 100)
                    .clipped()
            }
            .frame(width: 192)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
            )
            .shadow(color: Color.black.opacity(0.34), radius: 14, y: 6)
        }
        .buttonStyle(.plain)
        .help("Click to focus background browser tab")
    }

    private func confirmPill(_ pending: PendingConfirmation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(pending.summary)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color.white)
                .lineLimit(2)

            if !pending.reason.isEmpty {
                Text(pending.reason)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(red: 1.0, green: 0.74, blue: 0.34))
                    .lineLimit(2)
            }

            if !pending.commandPreview.isEmpty {
                Text(pending.commandPreview)
                    .font(.system(size: 10.5, weight: .regular, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.82))
                    .lineLimit(2)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }

            HStack(spacing: 6) {
                Button {
                    SafetyGate.shared.resolveConfirmation(approved: true)
                } label: {
                    Text("Confirm")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 4.5)
                        .background(Color(red: 0.14, green: 0.70, blue: 0.38), in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    SafetyGate.shared.resolveConfirmation(approved: true, allowSession: true)
                } label: {
                    Text("Allow this session")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(red: 0.50, green: 0.80, blue: 1.0))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(Color(red: 0.39, green: 0.70, blue: 1.0).opacity(0.18), in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    SafetyGate.shared.resolveConfirmation(approved: false)
                } label: {
                    Text("Cancel")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.85))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4.5)
                        .background(Color.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 324)
        .background {
            ZStack {
                DarkGlassPillBackdrop(cornerRadius: 18, isActive: visibility.isVisible)
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.black.opacity(0.90))
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color(red: 1.0, green: 0.70, blue: 0.25).opacity(0.55), lineWidth: 1.0)
            }
        }
        .shadow(color: Color.black.opacity(0.32), radius: 16, y: 6)
    }
}

private struct OrbPointerEmblem: View {
    let isListening: Bool

    var body: some View {
        if isListening {
            Image(systemName: "waveform")
                .font(.system(size: 12.5, weight: .bold))
                .foregroundStyle(Color(red: 0.08, green: 0.14, blue: 0.24))
        } else {
            // Sleek tilted Skydive-style pointer triangle inside the luminous blue orb
            Path { p in
                p.move(to: CGPoint(x: 2.5, y: 1.8))
                p.addLine(to: CGPoint(x: 13.4, y: 6.4))
                p.addLine(to: CGPoint(x: 8.6, y: 8.5))
                p.addLine(to: CGPoint(x: 6.2, y: 13.4))
                p.closeSubpath()
            }
            .fill(Color(red: 0.08, green: 0.16, blue: 0.28))
        }
    }
}
