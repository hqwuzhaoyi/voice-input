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
    static let pressEase = Animation.timingCurve(0.2, 0.0, 0.0, 1.0, duration: 0.15)
    static let morphSpring = Animation.spring(duration: 0.34, bounce: 0.0)
    static let enterEase = Animation.timingCurve(0.2, 0.0, 0.0, 1.0, duration: 0.22)
    static let exitEase = Animation.timingCurve(0.2, 0.0, 0.0, 1.0, duration: 0.15)
}

/// Press scale feedback for native SwiftUI `Button`s wrapping `EmilLargeOrbView`.
struct EmilOrbPressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
            .animation(EmilMotion.pressEase, value: configuration.isPressed)
    }
}

/// Crossfades an icon layer in place with crisp scale + opacity without tearing down view identity.
struct EmilMorphLayer<Content: View>: View {
    let active: Bool
    @ViewBuilder let content: Content

    var body: some View {
        content
            .opacity(active ? 1 : 0)
            .scaleEffect(active ? 1 : 0.90)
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

/// Adaptive 3-stage layout state for the v10 hardware keyboard deck.
enum KeyboardDeckStage: Equatable, Sendable {
    case idle
    case recording
    case editing
}

/// Content rendered inside the fixed `54pt` OLED strip above the v10 keyboard deck.
/// Strictly carries signals and user text only without explanatory narration.
enum IOSKeyboardHUDContent {
    case sessionInactive(onActivate: () -> Void)
    case idle
    case quickSettings(
        isRealtimeMode: Bool,
        enableLLMRewrite: Bool,
        onSelectRealtimeMode: (Bool) -> Void,
        onTogglePolish: () -> Void,
        onOpenHostSettings: () -> Void
    )
    case draft(
        buffer: KeyboardDraftBuffer,
        onDiscard: () -> Void,
        onCommit: () -> Void,
        onSelectOffset: (Int) -> Void
    )
    case starting
    case recording(
        levels: [Float],
        duration: TimeInterval,
        isRealtimeMode: Bool,
        isRealtimeConnected: Bool,
        liveTranscript: String
    )
    case processing(isPolishing: Bool)
    case success
    case error(message: String, onDismiss: () -> Void)
}

/// Blinking crimson caret rendered inside the keyboard pre-edit OLED draft strip.
private struct DraftCaretIndicator: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.55)) { timeline in
            let visible = Int(timeline.date.timeIntervalSinceReferenceDate / 0.55).isMultiple(of: 2)
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(VoiceInputTheme.danger)
                .frame(width: 2, height: 16)
                .opacity(visible ? 1.0 : 0.25)
        }
    }
}

private extension View {
    @ViewBuilder
    func disableScrollEdgeBlur() -> some View {
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectHidden(true, for: .all)
        } else {
            self
        }
    }
}

/// Fixed-height (`54pt`) zero-prose top OLED strip for `VoiceInputKeyboard`.
struct IOSKeyboardHUDStrip: View {
    let content: IOSKeyboardHUDContent

    var body: some View {
        ZStack {
            switch content {
            case .idle:
                Color.clear

            case .quickSettings(
                let isRealtimeMode,
                let enableLLMRewrite,
                let onSelectRealtimeMode,
                let onTogglePolish,
                let onOpenHostSettings
            ):
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        quickSettingChip(
                            title: "RT",
                            isSelected: isRealtimeMode,
                            accent: nil,
                            action: { onSelectRealtimeMode(true) }
                        )

                        quickSettingChip(
                            title: "HTTP",
                            isSelected: !isRealtimeMode,
                            accent: nil,
                            action: { onSelectRealtimeMode(false) }
                        )

                        Button(action: onTogglePolish) {
                            HStack(spacing: 3) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text("AI")
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                            .foregroundStyle(
                                enableLLMRewrite
                                    ? Color(red: 74 / 255, green: 222 / 255, blue: 128 / 255)
                                    : Color.white.opacity(0.72)
                            )
                            .padding(.horizontal, 9)
                            .frame(height: 26)
                            .background(
                                Capsule(style: .circular)
                                    .fill(
                                        enableLLMRewrite
                                            ? VoiceInputTheme.emerald.opacity(0.20)
                                            : Color.white.opacity(0.08)
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(enableLLMRewrite ? "关闭 AI 润色" : "开启 AI 润色")
                    }

                    Spacer(minLength: 4)

                    Button(action: onOpenHostSettings) {
                        HStack(spacing: 3) {
                            Text("App 设置")
                                .font(.system(size: 11.5, weight: .semibold))
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 10, weight: .bold))
                        }
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(
                            Capsule(style: .circular)
                                .fill(Color.white.opacity(0.20))
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开 App 完整设置")
                }
                .padding(.leading, 8)
                .padding(.trailing, 6)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(
                    Capsule(style: .circular)
                        .fill(VoiceInputTheme.hudSurface)
                )
                .overlay(
                    Capsule(style: .circular)
                        .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
                )

            case .sessionInactive(let onActivate):
                Button(action: onActivate) {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(VoiceInputTheme.warning)
                            .frame(width: 7, height: 7)
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(VoiceInputTheme.warning)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .background(
                        Capsule(style: .circular)
                            .fill(VoiceInputTheme.hudSurface)
                    )
                    .overlay(
                        Capsule(style: .circular)
                            .strokeBorder(VoiceInputTheme.warning.opacity(0.45), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("激活后台语音")

            case .draft(let buffer, let onDiscard, let onCommit, let onSelectOffset):
                let beforeChars = Array(buffer.textBeforeCursor.enumerated())
                let afterChars = Array(buffer.textAfterCursor.enumerated())
                let prefixCount = beforeChars.count

                HStack(spacing: 8) {
                    Button(action: onDiscard) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.84))
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(Color.white.opacity(0.13)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空草稿")

                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 0) {
                                ForEach(beforeChars, id: \.offset) { offset, ch in
                                    Text(ch == "\n" ? " ↵ " : String(ch))
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(
                                            ch == "\n"
                                                ? Color.white.opacity(0.45)
                                                : Color.white.opacity(0.95)
                                        )
                                        .fixedSize(horizontal: true, vertical: false)
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            onSelectOffset(offset)
                                        }
                                }

                                DraftCaretIndicator()
                                    .padding(.horizontal, 1)
                                    .id("draft_caret")

                                ForEach(afterChars, id: \.offset) { offset, ch in
                                    Text(ch == "\n" ? " ↵ " : String(ch))
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(
                                            ch == "\n"
                                                ? Color.white.opacity(0.45)
                                                : Color.white.opacity(0.82)
                                        )
                                        .fixedSize(horizontal: true, vertical: false)
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            onSelectOffset(prefixCount + offset + 1)
                                        }
                                }
                            }
                            .padding(.horizontal, 4)
                            .frame(minHeight: 28)
                        }
                        .disableScrollEdgeBlur()
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(height: 28)
                        .onAppear {
                            proxy.scrollTo("draft_caret", anchor: .center)
                        }
                        .onChange(of: buffer) { _, _ in
                            proxy.scrollTo("draft_caret", anchor: .center)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .clipped()

                    Button(action: onCommit) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(Color(red: 12 / 255, green: 20 / 255, blue: 15 / 255))
                            .frame(width: 34, height: 28)
                            .background(
                                Capsule(style: .circular)
                                    .fill(VoiceInputTheme.emerald)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("输入到光标处")
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(
                    Capsule(style: .circular)
                        .fill(VoiceInputTheme.hudSurface)
                )
                .overlay(
                    Capsule(style: .circular)
                        .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
                )

            case .starting:
                HStack(spacing: 9) {
                    VoicePulseDot(color: VoiceInputTheme.warning)
                    IOSStartingWaveformView()
                }
                .padding(.horizontal, 14)
                .frame(height: 40)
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

                if trimmed.isEmpty {
                    HStack(spacing: 9) {
                        VoicePulseDot(color: dotColor)
                        VoiceWaveformBarsView(levels: levels)
                        Text(VoiceInputFormatting.timerString(from: duration))
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Color.white.opacity(0.84))
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .background(
                        Capsule(style: .circular)
                            .fill(VoiceInputTheme.hudSurface)
                    )
                    .overlay(
                        Capsule(style: .circular)
                            .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
                    )
                } else {
                    HStack(spacing: 9) {
                        VoicePulseDot(color: dotColor)
                        VoiceWaveformBarsView(levels: levels)

                        ScrollViewReader { proxy in
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 0) {
                                    Text(trimmed)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(Color.white.opacity(0.94))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)

                                    Color.clear
                                        .frame(width: 1, height: 1)
                                        .id("kb_hud_tail")
                                }
                                .padding(.horizontal, 2)
                                .frame(minHeight: 28)
                            }
                            .disableScrollEdgeBlur()
                            .scrollBounceBehavior(.basedOnSize)
                            .frame(height: 28)
                            .onAppear {
                                proxy.scrollTo("kb_hud_tail", anchor: .trailing)
                            }
                            .onChange(of: trimmed) { _, _ in
                                proxy.scrollTo("kb_hud_tail", anchor: .trailing)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .clipped()

                        Text(VoiceInputFormatting.timerString(from: duration))
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Color.white.opacity(0.80))
                    }
                    .padding(.horizontal, 13)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(
                        Capsule(style: .circular)
                            .fill(VoiceInputTheme.hudSurface)
                    )
                    .overlay(
                        Capsule(style: .circular)
                            .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
                    )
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
                }
                .padding(.horizontal, 14)
                .frame(height: 36)
                .background(
                    Capsule(style: .circular)
                        .fill(VoiceInputTheme.hudSurface)
                )
                .overlay(
                    Capsule(style: .circular)
                        .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
                )

            case .success:
                Image(systemName: "checkmark")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(VoiceInputTheme.emerald)
                    .padding(.horizontal, 16)
                    .frame(height: 36)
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
                            .strokeBorder(VoiceInputTheme.emerald.opacity(0.45), lineWidth: 1)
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
                .frame(height: 36)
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

    private func quickSettingChip(
        title: String,
        isSelected: Bool,
        accent: Color?,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(isSelected ? (accent ?? Color.white) : Color.white.opacity(0.72))
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(
                    Capsule(style: .circular)
                        .fill(isSelected ? Color.white.opacity(0.22) : Color.white.opacity(0.08))
                )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - v10 Matte Sony PCM-D100 × ThinkPad Hardware Primitives

/// Matte hardware color palette without glossy specular highlights or plastic glow.
private enum AppleHardwarePalette {
    /// Shutter ring & recording crimson (`#FF3B30`).
    static let appleRed = Color(red: 255 / 255, green: 59 / 255, blue: 48 / 255)
    /// Matte cancel red (`#E02E24`) meeting >=4.8:1 contrast with white icon.
    static let cancelRed = Color(red: 224 / 255, green: 46 / 255, blue: 36 / 255)
    /// Matte elastomer red for ThinkPad TrackPoint dome (`#D42A22`).
    static let trackPointRed = Color(red: 212 / 255, green: 42 / 255, blue: 34 / 255)
    /// Charcoal round shutter keycap (`#2B2D33`).
    static let shutterCap = Color(red: 43 / 255, green: 45 / 255, blue: 51 / 255)
    /// Confirm key emerald (`#34C759`) with deep ink icon (`#0B1910`).
    static let emeraldConfirm = Color(red: 52 / 255, green: 199 / 255, blue: 89 / 255)
    static let emeraldInk = Color(red: 11 / 255, green: 25 / 255, blue: 16 / 255)
    /// Obsidian backdrop (`#141416`).
    static let obsidian = Color(red: 20 / 255, green: 20 / 255, blue: 22 / 255)

    static func aluminumBezelFill(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 58 / 255, green: 60 / 255, blue: 66 / 255)
            : Color(red: 220 / 255, green: 222 / 255, blue: 227 / 255)
    }

    static func aluminumBezelBorder(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.14)
    }

    static func fasciaFill(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 19 / 255, green: 20 / 255, blue: 23 / 255)
            : Color(red: 28 / 255, green: 29 / 255, blue: 33 / 255)
    }

    static func sideDialFill(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 36 / 255, green: 38 / 255, blue: 43 / 255)
            : Color(red: 56 / 255, green: 59 / 255, blue: 66 / 255)
    }

    static func lcdBackground(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 25 / 255, green: 34 / 255, blue: 31 / 255)
            : Color(red: 199 / 255, green: 208 / 255, blue: 203 / 255)
    }

    static func lcdInk(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 197 / 255, green: 216 / 255, blue: 206 / 255)
            : Color(red: 25 / 255, green: 32 / 255, blue: 29 / 255)
    }

    /// ThinkPad charcoal PBT matte keycap surface harmonizing with the left PCM-D100 fascia.
    static func pbtKeycapFill(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 44 / 255, green: 46 / 255, blue: 52 / 255)
            : Color(red: 35 / 255, green: 37 / 255, blue: 42 / 255)
    }

    static func pbtKeycapBorder(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.12) : Color.white.opacity(0.10)
    }

    static var pbtForeground: Color {
        Color(red: 245 / 255, green: 245 / 255, blue: 247 / 255)
    }

    static var recessWellFill: Color {
        Color(red: 21 / 255, green: 22 / 255, blue: 25 / 255)
    }
}

private extension View {
    /// Crisp Apple physical keycap grounding shadow (1pt bottom lip + soft ambient shadow).
    func appleKeycapShadow(_ colorScheme: ColorScheme) -> some View {
        self
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.54 : 0.40),
                radius: 0.5,
                x: 0,
                y: 1
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.24 : 0.14),
                radius: 2,
                x: 0,
                y: 1.5
            )
    }
}

/// Shared matte hardware keycap shell with `0.5pt` hairline border and grounding shadow.
private struct AppleMatteKeycapBackground: View {
    let fill: Color
    let border: Color
    let cornerRadius: CGFloat
    let colorScheme: ColorScheme

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(fill)
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(border, lineWidth: 0.5)
            )
            .appleKeycapShadow(colorScheme)
    }
}

/// Press scale button style tuned for the PCM-D100 deck (`0.96` per better-motion).
struct RecorderPadPressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .animation(EmilMotion.pressEase, value: configuration.isPressed)
    }
}

/// Tactile press scale style for hardware keycaps (`0.96` per better-motion).
struct TactileKeyPressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .animation(EmilMotion.pressEase, value: configuration.isPressed)
    }
}

/// Matte Sony PCM-D100 hardware recorder deck (`height: 104pt`, adaptive width across 3 stages):
/// anodized silver/titanium bezel + concentric matte black faceplate + monochrome LCD + red-ringed REC key.
struct RecorderHardwarePadView: View {
    let mode: EmilOrbMode
    let stage: KeyboardDeckStage
    let levels: [Float]
    let duration: TimeInterval
    let isRealtimeMode: Bool
    let isRealtimeConnected: Bool

    @Environment(\.colorScheme) private var colorScheme

    private var isRecording: Bool { mode == .recording }
    private var isStarting: Bool { mode == .starting }

    private var isProcessing: Bool {
        if case .processing = mode { return true }
        return false
    }

    private var isPolishing: Bool {
        if case .processing(let polishing) = mode { return polishing }
        return false
    }

    private var isCompactEditing: Bool {
        stage == .editing
    }

    private var averageEnergy: CGFloat {
        guard !levels.isEmpty else { return 0 }
        let sum = levels.reduce(Float(0), +)
        return min(1, max(0, CGFloat(sum) / CGFloat(levels.count)))
    }

    private var bezelBorderColor: Color {
        switch mode {
        case .starting:
            return VoiceInputTheme.warning.opacity(0.65)
        case .recording:
            if isRealtimeMode {
                return (isRealtimeConnected ? AppleHardwarePalette.emeraldConfirm : VoiceInputTheme.warning).opacity(0.62)
            }
            return AppleHardwarePalette.appleRed.opacity(0.58)
        default:
            return AppleHardwarePalette.aluminumBezelBorder(colorScheme)
        }
    }

    private var lcdBadgeText: String {
        switch mode {
        case .sessionInactive: return "OFF"
        case .idle: return isCompactEditing ? "EDT" : "RDY"
        case .starting: return isRealtimeMode ? "LINK" : "REC"
        case .recording:
            if isRealtimeMode {
                return isRealtimeConnected ? "LIVE" : "LINK"
            }
            return "REC"
        case .processing(let polishing):
            return polishing ? "AI" : "STT"
        case .success:
            return "OK"
        }
    }

    private var lcdTimerText: String {
        switch mode {
        case .sessionInactive:
            return "--:--"
        case .idle, .success:
            return isCompactEditing ? Self.mmss(duration) : "00:00"
        case .starting:
            return "00:01"
        case .recording, .processing:
            return Self.mmss(max(0, duration))
        }
    }

    private var silkscreenText: String {
        switch mode {
        case .sessionInactive: return "WAKE"
        case .starting, .recording: return "STOP"
        case .processing: return "BUSY"
        case .success: return "DONE"
        case .idle: return isCompactEditing ? "ADD" : "REC"
        }
    }

    private var ringColor: Color {
        switch mode {
        case .sessionInactive: return VoiceInputTheme.warning
        case .processing, .success: return Color.white.opacity(0.22)
        case .idle, .starting, .recording: return AppleHardwarePalette.appleRed
        }
    }

    private var silkColor: Color {
        switch mode {
        case .sessionInactive: return VoiceInputTheme.warning
        case .processing, .success: return Color.white.opacity(0.55)
        case .idle, .starting, .recording: return AppleHardwarePalette.appleRed
        }
    }

    private var litSegmentsL: Int {
        switch mode {
        case .sessionInactive: return 0
        case .idle: return 2
        case .starting: return 4
        case .recording:
            let peak = levels.prefix(5).max() ?? 0
            let raw = Double(max(averageEnergy, CGFloat(peak)))
            return min(16, max(4, Int((raw * 14.5).rounded()) + 3))
        case .processing: return 6
        case .success: return 16
        }
    }

    private var litSegmentsR: Int {
        switch mode {
        case .sessionInactive: return 0
        case .idle: return 2
        case .starting: return 3
        case .recording:
            let tailPeak = levels.suffix(4).max() ?? 0
            let raw = Double((averageEnergy * 0.8 + CGFloat(tailPeak) * 0.45))
            return min(16, max(3, Int((raw * 13.0).rounded()) + 2))
        case .processing: return 6
        case .success: return 16
        }
    }

    private static func mmss(_ duration: TimeInterval) -> String {
        let clamped = max(0, Int(duration.rounded(.down)))
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    var body: some View {
        ZStack {
            AppleMatteKeycapBackground(
                fill: AppleHardwarePalette.aluminumBezelFill(colorScheme),
                border: bezelBorderColor,
                cornerRadius: 18,
                colorScheme: colorScheme
            )

            // Inner concentric matte black faceplate (18 - 4 = 14pt radius)
            HStack(spacing: isCompactEditing ? 0 : 7) {
                if !isCompactEditing {
                    lcdPanel
                        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .leading)))
                }

                shutterColumn
            }
            .padding(.horizontal, isCompactEditing ? 5 : 7)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(AppleHardwarePalette.fasciaFill(colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
            )
            .padding(4)
        }
        .overlay(alignment: .trailing) {
            VStack(spacing: 3) {
                ForEach(0..<4, id: \.self) { _ in
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(0.24))
                        .frame(width: 2.5, height: 1.5)
                }
            }
            .padding(.vertical, 3)
            .frame(width: 3, height: 26)
            .background(
                Capsule(style: .continuous)
                    .fill(AppleHardwarePalette.sideDialFill(colorScheme))
            )
            .offset(x: 2)
            .opacity(isCompactEditing ? 0 : 1)
            .allowsHitTesting(false)
        }
        .frame(height: 104)
        .frame(maxWidth: .infinity)
        .animation(EmilMotion.ease, value: mode)
        .animation(.spring(response: 0.16, dampingFraction: 0.78), value: averageEnergy)
    }

    private var lcdPanel: some View {
        let lcdBg = AppleHardwarePalette.lcdBackground(colorScheme)
        let lcdInk = AppleHardwarePalette.lcdInk(colorScheme)

        return VStack(spacing: 2) {
            // dB scale
            HStack {
                Text("-40")
                Spacer(minLength: 0)
                Text("-12")
                Spacer(minLength: 0)
                Text("0dB")
            }
            .font(.system(size: 7, weight: .bold).monospacedDigit())
            .foregroundStyle(lcdInk.opacity(0.72))
            .padding(.leading, 10)

            // L / R 16-segment LCD meters
            VStack(spacing: 2.5) {
                lcdMeterRow(channel: "L", litCount: litSegmentsL, ink: lcdInk)
                lcdMeterRow(channel: "R", litCount: litSegmentsR, ink: lcdInk)
            }

            Spacer(minLength: 0)

            // Inverted status badge + tabular clock
            HStack(spacing: 4) {
                Text(lcdBadgeText)
                    .font(.system(size: 8, weight: .heavy))
                    .tracking(0.3)
                    .foregroundStyle(lcdBg)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(lcdInk)
                    )

                Spacer(minLength: 2)

                Text(lcdTimerText)
                    .font(.system(size: 14, weight: .heavy).monospacedDigit())
                    .tracking(-0.3)
                    .foregroundStyle(lcdInk)
            }

            // Bottom micro divider & engine status footer
            Rectangle()
                .fill(lcdInk.opacity(0.22))
                .frame(height: 0.5)

            HStack {
                Text("PCM 16k")
                Spacer(minLength: 2)
                if mode == .sessionInactive {
                    Text("HOLD")
                } else if isRealtimeMode {
                    HStack(spacing: 3) {
                        if isStarting || isRecording {
                            Circle()
                                .fill(isRealtimeConnected ? AppleHardwarePalette.emeraldConfirm : VoiceInputTheme.warning)
                                .frame(width: 4.5, height: 4.5)
                        }
                        Text((isStarting || (isRecording && !isRealtimeConnected)) ? "RT …" : "RT")
                    }
                } else {
                    Text("HTTP")
                }
            }
            .font(.system(size: 7.5, weight: .bold))
            .foregroundStyle(lcdInk.opacity(0.86))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(lcdBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.black.opacity(0.42), lineWidth: 1)
        )
    }

    private func lcdMeterRow(channel: String, litCount: Int, ink: Color) -> some View {
        HStack(spacing: 3) {
            Text(channel)
                .font(.system(size: 7.5, weight: .heavy))
                .foregroundStyle(ink)
                .frame(width: 7, alignment: .leading)

            HStack(spacing: 1.5) {
                ForEach(0..<16, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 0.5, style: .continuous)
                        .fill(index < litCount ? ink : ink.opacity(0.14))
                        .frame(maxWidth: .infinity)
                        .frame(height: 4.5)
                }
            }
        }
    }

    private var shutterColumn: some View {
        VStack(spacing: 4) {
            Text(silkscreenText)
                .font(.system(size: 7.5, weight: .heavy))
                .tracking(0.6)
                .foregroundStyle(silkColor)

            ZStack {
                Circle()
                    .strokeBorder(ringColor, lineWidth: 2.5)
                    .frame(width: 44, height: 44)

                ZStack {
                    Circle()
                        .fill(AppleHardwarePalette.shutterCap)
                        .frame(width: 33, height: 33)
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                        )
                        .shadow(color: Color.black.opacity(0.55), radius: 1, x: 0, y: 1)

                    EmilMorphLayer(active: mode == .idle) {
                        Circle()
                            .fill(AppleHardwarePalette.appleRed)
                            .frame(width: 11, height: 11)
                    }

                    EmilMorphLayer(active: mode == .sessionInactive) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VoiceInputTheme.warning)
                    }

                    EmilMorphLayer(active: isStarting || isRecording) {
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(
                                isRecording
                                    ? AppleHardwarePalette.appleRed
                                    : AppleHardwarePalette.appleRed.opacity(0.75)
                            )
                            .frame(width: 11, height: 11)
                    }

                    EmilMorphLayer(active: isProcessing) {
                        EmilOrbSpinnerView(active: isProcessing, isPolishing: isPolishing)
                            .scaleEffect(0.74)
                    }

                    EmilMorphLayer(active: mode == .success) {
                        EmilOrbCheckmarkView(active: mode == .success, size: 16)
                    }
                }
            }
        }
        .frame(width: 46)
    }
}

/// Independent ThinkPad charcoal PBT TrackPoint square hardware pad (`92×104pt` in idle, exact `104×104pt` square in editing).
struct TactileTrackPointKeyView: View {
    let joystickActive: Bool
    let litUp: Bool
    let litDown: Bool
    let litLeft: Bool
    let litRight: Bool
    let domeOffset: CGSize
    let isDisabled: Bool

    @Environment(\.colorScheme) private var colorScheme

    private var borderColor: Color {
        joystickActive
            ? AppleHardwarePalette.trackPointRed.opacity(0.72)
            : AppleHardwarePalette.pbtKeycapBorder(colorScheme)
    }

    private var cueColor: Color {
        AppleHardwarePalette.pbtForeground.opacity(0.45)
    }

    var body: some View {
        ZStack {
            AppleMatteKeycapBackground(
                fill: AppleHardwarePalette.pbtKeycapFill(colorScheme),
                border: borderColor,
                cornerRadius: 16,
                colorScheme: colorScheme
            )

            // Symmetrical 4-way edge cues inside the square hardware block
            Image(systemName: "chevron.up")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(cueColor)
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 9)

            Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(cueColor)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 9)

            Image(systemName: "chevron.left")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(cueColor)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 9)

            Image(systemName: "chevron.right")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(cueColor)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, 9)

            // Centered 44pt recessed circular well + 26pt matte elastomer crimson dome
            ZStack {
                Circle()
                    .fill(AppleHardwarePalette.recessWellFill)
                    .frame(width: 44, height: 44)
                    .overlay(
                        Circle()
                            .strokeBorder(
                                joystickActive
                                    ? AppleHardwarePalette.trackPointRed.opacity(0.70)
                                    : Color.white.opacity(0.14),
                                lineWidth: 0.5
                            )
                    )

                ZStack {
                    Circle()
                        .fill(AppleHardwarePalette.trackPointRed)
                        .frame(width: 26, height: 26)
                        .overlay(
                            Circle()
                                .strokeBorder(Color.black.opacity(0.24), lineWidth: 0.5)
                        )
                        .shadow(color: Color.black.opacity(0.28), radius: 1, x: 0, y: 1)

                    VStack(spacing: 3) {
                        ForEach(0..<3, id: \.self) { _ in
                            HStack(spacing: 3) {
                                ForEach(0..<3, id: \.self) { _ in
                                    Circle()
                                        .fill(Color(red: 90 / 255, green: 12 / 255, blue: 8 / 255).opacity(0.38))
                                        .frame(width: 1.8, height: 1.8)
                                }
                            }
                        }
                    }
                }
                .offset(domeOffset)
                .animation(.easeOut(duration: 0.08), value: domeOffset)

                if joystickActive {
                    directionPip(systemName: "chevron.up", lit: litUp).offset(y: -26)
                    directionPip(systemName: "chevron.down", lit: litDown).offset(y: 26)
                    directionPip(systemName: "chevron.left", lit: litLeft).offset(x: -26)
                    directionPip(systemName: "chevron.right", lit: litRight).offset(x: 26)
                }
            }
            .frame(width: 44, height: 44)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 104)
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .opacity(isDisabled ? 0.36 : 1.0)
        .animation(EmilMotion.ease, value: joystickActive)
        .animation(EmilMotion.ease, value: isDisabled)
    }

    private func directionPip(systemName: String, lit: Bool) -> some View {
        ZStack {
            Circle()
                .fill(lit ? AppleHardwarePalette.trackPointRed : AppleHardwarePalette.obsidian)
                .frame(width: 15, height: 15)
            Image(systemName: systemName)
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.white)
        }
        .opacity(lit ? 1.0 : 0.70)
        .scaleEffect(lit ? 1.15 : 1.0)
        .shadow(color: Color.black.opacity(0.20), radius: 1, x: 0, y: 0.5)
        .animation(.easeOut(duration: 0.08), value: lit)
    }
}

/// Top keycap of the right action column (`height: 48pt`, `maxWidth: .infinity`): ThinkPad charcoal PBT Delete key.
struct TactileDeleteKeyView: View {
    let isDisabled: Bool
    let isPressed: Bool

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            AppleMatteKeycapBackground(
                fill: AppleHardwarePalette.pbtKeycapFill(colorScheme),
                border: AppleHardwarePalette.pbtKeycapBorder(colorScheme),
                cornerRadius: 12,
                colorScheme: colorScheme
            )

            Image(systemName: "delete.left")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(AppleHardwarePalette.pbtForeground)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 48)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .scaleEffect(isPressed ? 0.96 : 1.0)
        .opacity(isDisabled ? 0.36 : 1.0)
        .animation(EmilMotion.pressEase, value: isPressed)
        .animation(EmilMotion.ease, value: isDisabled)
    }
}

/// Bottom keycap of the right action column (`height: 48pt`, `maxWidth: .infinity`):
/// Charcoal Return in `idle`, smoothly morphing into Matte Emerald Confirm (`✓`) in `editing`.
struct TactileReturnKeyView: View {
    let isCommitMode: Bool
    let isDisabled: Bool

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            AppleMatteKeycapBackground(
                fill: isCommitMode
                    ? AppleHardwarePalette.emeraldConfirm
                    : AppleHardwarePalette.pbtKeycapFill(colorScheme),
                border: isCommitMode
                    ? Color.black.opacity(0.10)
                    : AppleHardwarePalette.pbtKeycapBorder(colorScheme),
                cornerRadius: 12,
                colorScheme: colorScheme
            )

            EmilMorphLayer(active: !isCommitMode) {
                Image(systemName: "return")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(AppleHardwarePalette.pbtForeground)
            }

            EmilMorphLayer(active: isCommitMode) {
                Image(systemName: "checkmark")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(AppleHardwarePalette.emeraldInk)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 48)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .opacity(isDisabled ? 0.36 : 1.0)
        .animation(EmilMotion.enterEase, value: isCommitMode)
        .animation(EmilMotion.ease, value: isDisabled)
    }
}

/// Full-height recording Cancel keycap (`height: 104pt`, `maxWidth: .infinity`) shown only while recording.
struct TactileCancelKeyView: View {
    var body: some View {
        ZStack {
            AppleMatteKeycapBackground(
                fill: AppleHardwarePalette.cancelRed,
                border: Color.black.opacity(0.14),
                cornerRadius: 14,
                colorScheme: .dark
            )

            Image(systemName: "xmark")
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(Color.white)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 104)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// Top-right `34×34pt` matte circular settings gear toggle above the keyboard deck.
struct KeyboardSettingsGearButton: View {
    let isActive: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var fillColor: Color {
        if isActive {
            return AppleHardwarePalette.pbtKeycapFill(colorScheme)
        }
        return colorScheme == .dark
            ? Color.white.opacity(0.10)
            : Color.white.opacity(0.88)
    }

    private var borderColor: Color {
        if isActive {
            return Color.white.opacity(0.16)
        }
        return colorScheme == .dark
            ? Color.white.opacity(0.14)
            : Color.black.opacity(0.10)
    }

    private var iconColor: Color {
        if isActive {
            return AppleHardwarePalette.pbtForeground
        }
        return colorScheme == .dark
            ? AppleHardwarePalette.pbtForeground
            : Color(red: 28 / 255, green: 29 / 255, blue: 33 / 255)
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(fillColor)
                    .overlay(
                        Circle()
                            .strokeBorder(borderColor, lineWidth: 0.5)
                    )
                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.30 : 0.08), radius: 1, x: 0, y: 1)

                Image(systemName: "gearshape")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(iconColor)
            }
            .frame(width: 34, height: 34)
        }
        .buttonStyle(TactileKeyPressButtonStyle())
        .accessibilityLabel(isActive ? "关闭快捷设置" : "快捷设置")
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
                    .disableScrollEdgeBlur()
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
