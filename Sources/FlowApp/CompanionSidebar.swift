import SwiftUI
import AppKit
import FlowCore

/// Scribe's blue comes from the illuminated bar in its app icon.
enum ScribePalette {
    private static func adaptive(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static let paper = adaptive(0xFFFFFF, 0x191C22)
    static let sidebar = adaptive(0xF0F4FA, 0x222730)
    static let ink = adaptive(0x182335, 0xEDF2FB)
    static let muted = adaptive(0x5C6B7E, 0xAAB7C9)
    static let blue = adaptive(0x1066BF, 0x76C7FF)
    static let amber = adaptive(0x995107, 0xFFBF70)
    static let line = ink.opacity(0.11)
    static let wash = ink.opacity(0.04)
}

struct CompanionSidebar: View {
    let controller: AppController
    @Binding var selection: SettingsTab
    let showShortcut: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Group {
                    if let icon = NSImage(named: "AppIcon") {
                        Image(nsImage: icon).resizable().interpolation(.high)
                    } else {
                        Image(systemName: "waveform")
                            .font(.system(size: 21, weight: .semibold))
                            .foregroundStyle(PillPalette.glacier)
                            .frame(width: 34, height: 34)
                            .background(Color(white: 0.15), in: .rect(cornerRadius: 9))
                    }
                }
                .frame(width: 42, height: 42)
                .accessibilityHidden(true)
                Text("Scribe")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .tracking(-0.6)
                    .foregroundStyle(ScribePalette.ink)
            }
            .padding(.leading, 20)
            .padding(.top, 44)
            .padding(.bottom, 26)

            VStack(spacing: 4) {
                ForEach(SettingsTab.allCases) { tab in
                    if tab == .dictionary || tab == .localAI {
                        Rectangle()
                            .fill(ScribePalette.line)
                            .frame(height: 1)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                    }
                    SidebarItem(tab: tab, selected: tab == selection) {
                        selection = tab
                    }
                }
            }
            .padding(.horizontal, 13)

            Spacer(minLength: 12)
            VoiceRibbon()
                .frame(maxHeight: 120)
                .padding(.bottom, 12)
            DictationStatus(controller: controller) { tab in
                if tab == .settings { showShortcut() }
                else { selection = tab }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 18)
        }
        .frame(width: 208)
        .frame(maxHeight: .infinity, alignment: .top)
        .background {
            ScribePalette.sidebar
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
        }
    }
}

private struct SidebarItem: View {
    let tab: SettingsTab
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(selected ? ScribePalette.blue : ScribePalette.muted)
                    .frame(width: 21)
                Text(tab.rawValue)
                    .font(.system(size: 14, weight: selected ? .semibold : .medium))
                Spacer(minLength: 0)
                if hovered {
                    Text("⌘\(String(tab.keyEquivalent.character))")
                        .font(.callout)
                        .foregroundStyle(ScribePalette.muted)
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(selected ? ScribePalette.blue : ScribePalette.ink)
            .padding(.horizontal, 12)
            .frame(height: 39)
            .background(selected ? ScribePalette.blue.opacity(0.12) :
                        (hovered ? ScribePalette.wash : .clear), in: .rect(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .keyboardShortcut(tab.keyEquivalent, modifiers: .command)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct DictationStatus: View {
    let controller: AppController
    let navigate: (SettingsTab) -> Void
    @State private var hovered = false

    private var status: (title: String, color: Color) {
        if !controller.permissions.allGranted { return ("Finish setup", .orange) }
        if !controller.hotkeyActive { return ("Shortcut inactive", .orange) }
        switch controller.phase {
        case .listening: return ("Listening", ScribePalette.blue)
        case .transcribing: return ("Transcribing", ScribePalette.blue)
        case .polishing: return ("Rewriting", ScribePalette.blue)
        default:
            if controller.isWarmingModel { return ("Getting ready…", ScribePalette.muted) }
            if controller.lastWarmError != nil { return ("Check speech model", .orange) }
            return ("Ready to dictate", .green)
        }
    }

    var body: some View {
        let key = controller.settings.triggerKey
        let hold = controller.settings.triggerBehavior == .holdToTalk
        let retry = controller.permissions.allGranted && !controller.hotkeyActive
        let checkModel = controller.permissions.allGranted && controller.lastWarmError != nil && !controller.isWarmingModel
        Button {
            if retry {
                controller.restartHotkey()
            } else {
                navigate(checkModel ? .localAI : .settings)
            }
        } label: {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 9) {
                    Circle()
                        .fill(status.color)
                        .frame(width: 8, height: 8)
                        .background(status.color.opacity(0.15), in: Circle().inset(by: -4))
                    Text(status.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(ScribePalette.ink)
                }
                if retry {
                    Text("Restart shortcut")
                } else if !controller.permissions.allGranted {
                    Text("Review permissions")
                } else if checkModel {
                    Text("Open Speech & AI")
                } else {
                    HStack(spacing: 5) {
                        Text(hold ? "Hold" : "Press")
                        Text(key.shortLabel)
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 6)
                            .frame(height: 21)
                            .background(ScribePalette.paper.opacity(0.8), in: .rect(cornerRadius: 5))
                            .overlay {
                                RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(ScribePalette.line, lineWidth: 1)
                            }
                        Text("to talk")
                    }
                }
            }
            .font(.callout)
            .foregroundStyle(ScribePalette.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(hovered ? ScribePalette.wash : Color.clear, in: .rect(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(retry ? "Restart the dictation shortcut" : "Open \(checkModel ? "Speech & AI" : "Settings")")
    }
}

private extension TriggerKey {
    var shortLabel: String {
        switch self {
        case .rightOption: "Right ⌥"
        case .leftOption: "Left ⌥"
        case .rightCommand: "Right ⌘"
        case .globeFn: "Globe / fn"
        }
    }
}

/// The sidebar responds only to the pointer. The recording pill owns the live audio meter.
private struct VoiceRibbon: View {
    @Environment(\.appearsActive) private var active
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pointer: CGPoint?
    @State private var responding = false
    @State private var motion = RibbonMotion()

    var body: some View {
        TimelineView(.animation(
            minimumInterval: responding ? nil : 1.0 / 30,
            paused: reduceMotion || (!active && !responding)
        )) { timeline in
            let frame = motion.frame(at: timeline.date, pointer: pointer, reduceMotion: reduceMotion)
            Canvas { context, size in
                frame.draw(in: &context, size: size)
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let location): pointer = location
            case .ended: pointer = nil
            }
        }
        .onChange(of: active) { if !active { pointer = nil } }
        .task(id: pointer != nil) {
            // Keep the display's refresh rate through the release, even over an inactive window.
            if pointer != nil {
                responding = true
            } else if responding {
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { responding = false }
            }
        }
        .gesture(WindowDragGesture())
        .accessibilityHidden(true)
    }
}

/// Sample both springs on the display clock so fast pointer events don't speed up the wave.
private final class RibbonMotion {
    private var lastTick: Date?
    private var time = 0.0
    private var position = CGPoint.zero.animatableData
    private var velocity = CGPoint.zero.animatableData
    private var pull = 0.0
    private var pullVelocity = 0.0

    func frame(at date: Date, pointer: CGPoint?, reduceMotion: Bool) -> RibbonFrame {
        let dt = min(0.05, max(0, date.timeIntervalSince(lastTick ?? date)))
        lastTick = date
        if reduceMotion {
            return RibbonFrame(time: 0, cursor: pointer ?? .zero, pull: 0, light: pointer == nil ? 0 : 1)
        }

        if let pointer {
            if abs(pull) < 0.001 {
                position = pointer.animatableData
                velocity = .zero
            }
            Spring(duration: 0.24, bounce: 0.14).update(
                value: &position, velocity: &velocity, target: pointer.animatableData, deltaTime: dt
            )
        }
        Spring(duration: pointer == nil ? 0.72 : 0.38, bounce: 0.24).update(
            value: &pull, velocity: &pullVelocity, target: pointer == nil ? 0 : 1, deltaTime: dt
        )
        time += dt * (0.76 + 0.58 * pull)
        return RibbonFrame(time: time, cursor: CGPoint(x: position.first, y: position.second),
                           pull: pull, light: min(1, max(0, pull)))
    }
}

private struct RibbonFrame {
    let time: Double
    let cursor: CGPoint
    let pull: Double
    let light: Double

    func draw(in context: inout GraphicsContext, size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let ink = GraphicsContext.Shading.linearGradient(
            Gradient(colors: [.cyan, .blue, .indigo, .cyan]),
            startPoint: .zero, endPoint: CGPoint(x: size.width, y: size.height * 0.35)
        )
        // Calculate the spine, width and twist once per cross-section, shared by all 41 strands.
        let sections = (0...72).map { index in
            let x = Double(index) / 72
            let offset = x - cursor.x / size.width
            let influence = pull * exp(-19 * offset * offset)
            let phase = (x - 0.54) * 6.8 - time + 0.48 * influence
            let width = (0.12 + 0.15 * sin(.pi * x)) * sin(phase)
            let twist = 0.088 * cos(phase + 0.52 * sin(time * 0.73))
            let drift = 0.08 * cos(phase * 1.8 + 0.46 * time) + 0.036 * sin(4.2 * x + time)
            let ripple = 0.058 * sin(15 * offset - 2.65 * time)
            let attraction = (cursor.y / size.height - 0.5 - drift) * 0.52
            let center = 0.5 + drift + influence * (attraction + ripple)
            return (x: x * size.width, center: center, span: width * (1 - 0.43 * influence), twist: twist)
        }

        var points = [CGPoint](repeating: .zero, count: sections.count)
        var highlights = Path()
        for strand in 0...40 {
            let t = Double(strand) / 20 - 1
            for (i, section) in sections.enumerated() {
                let y = section.center + t * section.span + (1 - t * t) * section.twist
                points[i] = CGPoint(x: section.x, y: y * size.height)
            }
            var path = Path()
            path.addLines(points)
            context.opacity = 0.29 + 0.12 * abs(t)
            context.stroke(path, with: ink, lineWidth: 0.8)
            if light > 0.001 { highlights.addPath(path) }
        }
        if light > 0.001 {
            context.opacity = light
            context.stroke(highlights, with: .radialGradient(
                Gradient(colors: [PillPalette.glacier, .cyan.opacity(0.34), .clear]),
                center: cursor, startRadius: 0, endRadius: size.width * 0.33
            ), lineWidth: 1)
        }
    }
}

struct PageHeader<Trailing: View>: View {
    let title: String
    let count: Int?
    @ViewBuilder let trailing: Trailing

    init(_ title: String, count: Int?, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.count = count
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 28, weight: .bold))
                .tracking(-0.7)
                .foregroundStyle(ScribePalette.ink)
                .accessibilityAddTraits(.isHeader)
            if let count, count > 0 {
                Text(count.formatted())
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(ScribePalette.muted)
                    .padding(.horizontal, 8)
                    .frame(minWidth: 24, minHeight: 24)
                    .background(ScribePalette.wash, in: Capsule())
                    .accessibilityLabel("\(count) saved \(count == 1 ? "dictation" : "dictations")")
            }
            Spacer(minLength: 0)
            trailing
        }
        .frame(minHeight: 38)
        .padding(.top, 44)
        .padding(.bottom, 24)
        .background {
            Color.clear.contentShape(Rectangle()).gesture(WindowDragGesture())
        }
    }
}
