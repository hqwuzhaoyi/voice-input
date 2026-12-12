import SwiftUI

/// Visual phase rendered inside the persistent `EmilLargeOrbView`.
enum EmilOrbMode: Equatable, Sendable {
    case sessionInactive
    case idle
    case starting
    case recording
    case processing(isPolishing: Bool)
    case success
}

/// Tactile surface appearance for the 52pt circular flanking buttons (`⌫`/`✕` and `⏎`/`✓`).
enum EmilCircularButtonStyle: Equatable, Sendable {
    case neutral
    case inverted
    case dangerActive
}

/// Shared Emil Kowalski timing constants and icon-crossfade container.
/// Pure SwiftUI so `VoiceInputiOS`, `VoiceInputKeyboard`, and `VoiceInputWidgets` all compile safely.
enum EmilMotion {
    static let duration: TimeInterval = 0.19
    static let ease = Animation.timingCurve(0.23, 1.0, 0.32, 1.0, duration: duration)
    static let pressEase = Animation.timingCurve(0.23, 1.0, 0.32, 1.0, duration: 0.14)
}

/// Press scale feedback for native SwiftUI `Button`s wrapping `EmilLargeOrbView`.
struct EmilOrbPressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
            .animation(EmilMotion.pressEase, value: configuration.isPressed)
    }
}

/// Crossfades an icon layer in place with subtle scale + blur + opacity without tearing down view identity.
struct EmilMorphLayer<Content: View>: View {
    let active: Bool
    @ViewBuilder let content: Content

    var body: some View {
        content
            .opacity(active ? 1 : 0)
            .scaleEffect(active ? 1 : 0.84)
            .blur(radius: active ? 0 : 2)
            .animation(EmilMotion.ease, value: active)
            .allowsHitTesting(false)
    }
}

/// Gentle animated low-level wave pattern shown immediately during the 0ms optimistic `starting` phase.
struct IOSStartingWaveformView: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.14)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let levels = (0..<9).map { idx -> Float in
                let phase = sin(t * 6.0 + Double(idx) * 0.72) * 0.5 + 0.5
                let centerWeight = 1.0 - abs(Double(idx) - 4.0) * 0.11
                return Float((0.12 + phase * 0.18) * centerWeight)
            }
            VoiceWaveformBarsView(levels: levels)
        }
    }
}

/// Vector checkmark stroke shape animated via `.trim(from: 0, to:)` on insertion completion.
struct EmilCheckmarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.width * 0.18, y: rect.height * 0.52))
        path.addLine(to: CGPoint(x: rect.width * 0.40, y: rect.height * 0.74))
        path.addLine(to: CGPoint(x: rect.width * 0.82, y: rect.height * 0.28))
        return path
    }
}

/// Stroke-drawn emerald checkmark shown inside the orb upon completion.
struct EmilOrbCheckmarkView: View {
    let active: Bool
    let size: CGFloat

    @State private var drawn = false

    var body: some View {
        EmilCheckmarkShape()
            .trim(from: 0, to: drawn ? 1 : 0)
            .stroke(
                VoiceInputTheme.emerald,
                style: StrokeStyle(lineWidth: 3.4, lineCap: .round, lineJoin: .round)
            )
            .frame(width: size, height: size)
            .onChange(of: active) { _, nowActive in
                if nowActive {
                    drawn = false
                    withAnimation(.timingCurve(0.23, 1.0, 0.32, 1.0, duration: 0.24).delay(0.03)) {
                        drawn = true
                    }
                } else {
                    drawn = false
                }
            }
            .onAppear {
                if active {
                    drawn = true
                }
            }
    }
}

/// Rotating minimal arc + optional AI-polish sparkles indicator inside the obsidian orb.
struct EmilOrbSpinnerView: View {
    let active: Bool
    let isPolishing: Bool

    @State private var spinning = false
    @State private var sparklePulse = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.22), lineWidth: 3)
                .frame(width: 30, height: 30)

            Circle()
                .trim(from: 0, to: 0.28)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .frame(width: 30, height: 30)
                .rotationEffect(.degrees(spinning ? 360 : 0))

            if isPolishing {
                Image(systemName: "sparkles")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(sparklePulse ? 1.0 : 0.65))
                    .offset(x: 15, y: -15)
            }
        }
        .onChange(of: active) { _, nowActive in
            syncAnimations(running: nowActive)
        }
        .onAppear {
            syncAnimations(running: active)
        }
    }

    private func syncAnimations(running: Bool) {
        if running {
            spinning = false
            withAnimation(.linear(duration: 0.78).repeatForever(autoreverses: false)) {
                spinning = true
            }
            withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                sparklePulse = true
            }
        } else {
            withAnimation(.linear(duration: 0.1)) {
                spinning = false
                sparklePulse = false
            }
        }
    }
}

/// Persistent pure-black orb (`84pt` default) handling all tap-to-start/tap-to-stop states cleanly.
struct EmilLargeOrbView: View {
    var orbSize: CGFloat = 84
    let mode: EmilOrbMode
    let levels: [Float]
    let isPressed: Bool

    @Environment(\.colorScheme) private var colorScheme

    private var isRecording: Bool {
        mode == .recording
    }

    private var isProcessing: Bool {
        if case .processing = mode { return true }
        return false
    }

    private var isPolishing: Bool {
        if case .processing(let polishing) = mode { return polishing }
        return false
    }

    private var averageEnergy: CGFloat {
        guard !levels.isEmpty else { return 0 }
        let sum = levels.reduce(Float(0), +)
        return min(1, max(0, CGFloat(sum) / CGFloat(levels.count)))
    }

    private var effectiveScale: CGFloat {
        if isPressed { return 0.93 }
        if isRecording { return 1.0 + averageEnergy * 0.04 }
        return 1.0
    }

    var body: some View {
        ZStack {
            if isRecording {
                Circle()
                    .stroke(VoiceInputTheme.danger.opacity(0.30 + averageEnergy * 0.25), lineWidth: 1.5)
                    .padding(-5)
                    .transition(.opacity)
            }

            Circle()
                .fill(VoiceInputTheme.hudSurface)
                .overlay {
                    if colorScheme == .dark {
                        Circle()
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                    }
                }
                .shadow(
                    color: Color.black.opacity(colorScheme == .dark ? 0.48 : 0.20),
                    radius: colorScheme == .dark ? 13 : 11,
                    x: 0,
                    y: colorScheme == .dark ? 6 : 5
                )

            EmilMorphLayer(active: mode == .sessionInactive) {
                VStack(spacing: 3) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("激活语音")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.88))
                }
            }

            EmilMorphLayer(active: mode == .idle) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(.white)
            }

            EmilMorphLayer(active: mode == .starting) {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.white.opacity(0.92))
                    .frame(width: 22, height: 22)
            }

            EmilMorphLayer(active: isRecording) {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(VoiceInputTheme.danger)
                    .frame(width: 22, height: 22)
            }

            EmilMorphLayer(active: isProcessing) {
                EmilOrbSpinnerView(active: isProcessing, isPolishing: isPolishing)
            }

            EmilMorphLayer(active: mode == .success) {
                EmilOrbCheckmarkView(active: mode == .success, size: round(orbSize * 0.36))
            }
        }
        .frame(width: orbSize, height: orbSize)
        .overlay(alignment: .topTrailing) {
            if mode == .sessionInactive {
                ZStack {
                    Circle()
                        .fill(VoiceInputTheme.warning)
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(VoiceInputTheme.hudSurface)
                }
                .frame(width: 18, height: 18)
                .overlay(
                    Circle()
                        .stroke(VoiceInputTheme.hudSurface, lineWidth: 2)
                )
                .offset(x: -2, y: 2)
                .transition(.opacity.combined(with: .scale(scale: 0.75)))
            }
        }
        .contentShape(Circle())
        .scaleEffect(effectiveScale)
        .animation(EmilMotion.pressEase, value: isPressed)
        .animation(.spring(response: 0.16, dampingFraction: 0.78), value: averageEnergy)
        .animation(EmilMotion.ease, value: mode)
    }
}

/// Content rendered inside the fixed `54pt` HUD strip above the keyboard orb row.
enum IOSKeyboardHUDContent {
    case sessionInactive(onActivate: () -> Void)
    case idle(autoReturn: Bool)
    case starting
    case recording(
        levels: [Float],
        duration: TimeInterval,
        isRealtimeMode: Bool,
        isRealtimeConnected: Bool,
        liveTranscript: String
    )
    case processing(isPolishing: Bool)
    case success(autoReturned: Bool)
    case error(message: String, onDismiss: () -> Void)
}

/// Fixed-height (`54pt`) top HUD strip for `VoiceInputKeyboard`, matching the macOS capsule visual language.
struct IOSKeyboardHUDStrip: View {
    let content: IOSKeyboardHUDContent

    var body: some View {
        ZStack {
            switch content {
            case .sessionInactive(let onActivate):
                Button(action: onActivate) {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(VoiceInputTheme.warning)
                            .frame(width: 7, height: 7)
                        Text("需先激活后台语音，轻点下方开启")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color(red: 146 / 255, green: 64 / 255, blue: 14 / 255))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        Capsule(style: .circular)
                            .fill(VoiceInputTheme.warning.opacity(0.14))
                    )
                    .overlay(
                        Capsule(style: .circular)
                            .strokeBorder(VoiceInputTheme.warning.opacity(0.34), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)

            case .idle(let autoReturn):
                Text(autoReturn ? "轻点麦克风开始说话 · 自动上屏" : "轻点麦克风开始说话")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

            case .starting:
                HStack(spacing: 9) {
                    VoicePulseDot(color: VoiceInputTheme.warning)
                    IOSStartingWaveformView()
                    Text("启动麦克风…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(
                    Capsule(style: .circular)
                        .fill(VoiceInputTheme.hudSurface)
                )
                .overlay(
                    Capsule(style: .circular)
                        .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
                )

            case .recording(let levels, let duration, let isRealtimeMode, let isRealtimeConnected, let liveTranscript):
                let trimmed = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                let dotColor: Color = isRealtimeMode
                    ? (isRealtimeConnected ? VoiceInputTheme.emerald : VoiceInputTheme.warning)
                    : VoiceInputTheme.danger

                VStack(spacing: 4) {
                    HStack(spacing: 9) {
                        VoicePulseDot(color: dotColor)
                        VoiceWaveformBarsView(levels: levels)
                        Text(VoiceInputFormatting.timerString(from: duration))
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Color.white.opacity(0.76))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(
                        Capsule(style: .circular)
                            .fill(VoiceInputTheme.hudSurface)
                    )
                    .overlay(
                        Capsule(style: .circular)
                            .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
                    )

                    if !trimmed.isEmpty {
                        ScrollViewReader { proxy in
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 0) {
                                    Text(trimmed)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)

                                    Color.clear
                                        .frame(width: 1, height: 1)
                                        .id("kb_hud_tail")
                                }
                            }
                            .onAppear {
                                proxy.scrollTo("kb_hud_tail", anchor: .trailing)
                            }
                            .onChange(of: trimmed) { _, _ in
                                proxy.scrollTo("kb_hud_tail", anchor: .trailing)
                            }
                        }
                        .frame(maxWidth: 332, maxHeight: 16)
                        .mask(
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0),
                                    .init(color: .black, location: 0.08),
                                    .init(color: .black, location: 1)
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                    }
                }

            case .processing(let isPolishing):
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)

                    if isPolishing {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.88))
                    }

                    Text(isPolishing ? "AI 润色中…" : "识别中…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .lineLimit(1)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 6)
                .background(
                    Capsule(style: .circular)
                        .fill(VoiceInputTheme.hudSurface)
                )
                .overlay(
                    Capsule(style: .circular)
                        .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
                )

            case .success(let autoReturned):
                HStack(spacing: 6) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(VoiceInputTheme.emerald)
                    if autoReturned {
                        Image(systemName: "return")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.9))
                    }
                    Text(autoReturned ? "已上屏并回车" : "已上屏")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(red: 74 / 255, green: 222 / 255, blue: 128 / 255))
                        .lineLimit(1)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 6)
                .background(
                    Capsule(style: .circular)
                        .fill(VoiceInputTheme.hudSurface)
                )
                .overlay(
                    Capsule(style: .circular)
                        .fill(VoiceInputTheme.emerald.opacity(0.14))
                )
                .overlay(
                    Capsule(style: .circular)
                        .strokeBorder(VoiceInputTheme.emerald.opacity(0.42), lineWidth: 1)
                )

            case .error(let message, let onDismiss):
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(VoiceInputTheme.danger)

                    Text(message)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .lineLimit(1)

                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.8))
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(Color.white.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    Capsule(style: .circular)
                        .fill(VoiceInputTheme.hudSurface)
                )
                .overlay(
                    Capsule(style: .circular)
                        .strokeBorder(VoiceInputTheme.danger.opacity(0.52), lineWidth: 1)
                )
            }
        }
        .frame(height: 54)
        .frame(maxWidth: .infinity)
    }
}

/// Dark obsidian HUD card rendered in the iOS host app stage during `starting` and `recording`.
struct IOSAppRecordingHUDCard: View {
    let isStarting: Bool
    let levels: [Float]
    let duration: TimeInterval
    let isRealtimeMode: Bool
    let isRealtimeConnected: Bool
    let liveTranscript: String

    private var trimmedTranscript: String {
        liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var statusDotColor: Color {
        if isStarting { return VoiceInputTheme.warning }
        if isRealtimeMode {
            return isRealtimeConnected ? VoiceInputTheme.emerald : VoiceInputTheme.warning
        }
        return VoiceInputTheme.danger
    }

    var body: some View {
        if isStarting {
            HStack(spacing: 9) {
                VoicePulseDot(color: statusDotColor)
                IOSStartingWaveformView()
                Text("启动麦克风…")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.92))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(
                Capsule(style: .circular)
                    .fill(VoiceInputTheme.hudSurface)
            )
            .overlay(
                Capsule(style: .circular)
                    .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.14), radius: 12, x: 0, y: 6)
        } else if trimmedTranscript.isEmpty {
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    VoicePulseDot(color: statusDotColor)
                    VoiceWaveformBarsView(levels: levels)
                    Text(VoiceInputFormatting.timerString(from: duration))
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color.white.opacity(0.72))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(
                    Capsule(style: .circular)
                        .fill(VoiceInputTheme.hudSurface)
                )
                .overlay(
                    Capsule(style: .circular)
                        .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.14), radius: 12, x: 0, y: 6)

                Text("正在聆听…")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    VoicePulseDot(color: statusDotColor)
                    VoiceWaveformBarsView(levels: levels)
                    Spacer(minLength: 8)
                    Text(VoiceInputFormatting.timerString(from: duration))
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color.white.opacity(0.72))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                Rectangle()
                    .fill(Color.white.opacity(0.08))
                    .frame(height: 1)

                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(trimmedTranscript)
                                .font(.system(size: 15.5, weight: .regular))
                                .foregroundStyle(Color.white.opacity(0.93))
                                .lineSpacing(5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)

                            Color.clear
                                .frame(height: 1)
                                .id("ios_app_live_tail")
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                    }
                    .frame(minHeight: 72, maxHeight: 220)
                    .fixedSize(horizontal: false, vertical: true)
                    .onAppear {
                        proxy.scrollTo("ios_app_live_tail", anchor: .bottom)
                    }
                    .onChange(of: trimmedTranscript) { _, _ in
                        proxy.scrollTo("ios_app_live_tail", anchor: .bottom)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(VoiceInputTheme.hudSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.16), radius: 14, x: 0, y: 8)
        }
    }
}

/// 52pt full-circle contextual button (`⌫` / `✕` on left, `⏎` / `✓` on right) harmonizing with `EmilLargeOrbView`.
struct EmilCircularActionButton: View {
    let primarySystemImage: String
    let secondarySystemImage: String
    let showSecondary: Bool
    var style: EmilCircularButtonStyle = .neutral
    var dimmed: Bool = false
    var primaryOffsetX: CGFloat = 0

    @Environment(\.colorScheme) private var colorScheme

    private var fillColor: Color {
        switch style {
        case .neutral:
            return colorScheme == .dark
                ? Color(red: 39 / 255, green: 40 / 255, blue: 46 / 255)
                : Color.white.opacity(0.94)
        case .inverted:
            return colorScheme == .dark
                ? Color(red: 243 / 255, green: 244 / 255, blue: 246 / 255)
                : VoiceInputTheme.hudSurface
        case .dangerActive:
            return Color(red: 220 / 255, green: 38 / 255, blue: 38 / 255)
        }
    }

    private var strokeColor: Color {
        switch style {
        case .neutral:
            return colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
        case .inverted, .dangerActive:
            return .clear
        }
    }

    private var foregroundColor: Color {
        switch style {
        case .neutral:
            return .primary
        case .inverted:
            return colorScheme == .dark ? VoiceInputTheme.hudSurface : .white
        case .dangerActive:
            return .white
        }
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(fillColor)
                .overlay(
                    Circle()
                        .strokeBorder(strokeColor, lineWidth: 1)
                )
                .shadow(
                    color: Color.black.opacity(colorScheme == .dark ? 0.34 : 0.06),
                    radius: style == .dangerActive ? 8 : (colorScheme == .dark ? 5 : 3),
                    x: 0,
                    y: style == .dangerActive ? 3 : 2
                )

            EmilMorphLayer(active: !showSecondary) {
                Image(systemName: primarySystemImage)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(foregroundColor)
                    .offset(x: primaryOffsetX)
            }

            EmilMorphLayer(active: showSecondary) {
                Image(systemName: secondarySystemImage)
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(foregroundColor)
            }
        }
        .frame(width: 52, height: 52)
        .contentShape(Circle())
        .scaleEffect(style == .dangerActive ? 1.08 : 1.0)
        .opacity(dimmed ? 0.28 : 1.0)
        .animation(EmilMotion.ease, value: showSecondary)
        .animation(EmilMotion.ease, value: style)
        .animation(EmilMotion.ease, value: dimmed)
    }
}
