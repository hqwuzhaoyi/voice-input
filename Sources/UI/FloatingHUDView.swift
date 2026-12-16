import SwiftUI

/// Floating dark HUD capsule rendered inside `FloatingHUDController`'s non-activating `NSPanel`.
/// Expression-first Impeccable craft: minimal `#111214` capsule, zero redundant copy,
/// fixed-height auto-scrolling tail viewport for Realtime captions, and snappy checkmark feedback.
struct FloatingHUDView: View {
    let coordinator: AppCoordinator

    private enum HUDVisualPhase: Equatable {
        case idle
        case starting(locked: Bool)
        case recordingCompact(locked: Bool)
        case recordingWithTranscript(locked: Bool)
        case processing(isPolishing: Bool)
        case success(isPasted: Bool)
        case error
    }

    private var visualPhase: HUDVisualPhase {
        switch coordinator.hudState {
        case .idle:
            return .idle
        case .starting(let locked):
            return .starting(locked: locked)
        case .recording(let locked, _, let liveTranscript):
            let hasText = !liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return hasText ? .recordingWithTranscript(locked: locked) : .recordingCompact(locked: locked)
        case .transcribing:
            return .processing(isPolishing: false)
        case .polishing:
            return .processing(isPolishing: true)
        case .success(let result, _):
            if case .pasted = result {
                return .success(isPasted: true)
            }
            return .success(isPasted: false)
        case .error:
            return .error
        }
    }

    var body: some View {
        Group {
            switch coordinator.hudState {
            case .idle:
                EmptyView()

            case .starting(let locked):
                startingCapsule(locked: locked)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))

            case .recording(let locked, _, let liveTranscript):
                recordingCapsule(locked: locked, liveTranscript: liveTranscript)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))

            case .transcribing:
                processingPill(isPolishing: false)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))

            case .polishing:
                processingPill(isPolishing: true)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))

            case .success(let result, _):
                successPill(result: result)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))

            case .error(let message, let canRetry):
                errorPill(message: message, canRetry: canRetry)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }
        }
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: visualPhase)
    }

    // MARK: - Starting & Recording State

    private func startingCapsule(locked: Bool) -> some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
                .colorScheme(.dark)
            WaveformBarsView(levels: Array(repeating: 0.06, count: 9))
            if locked {
                Button {
                    Task { await coordinator.cancelRecording() }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.76))
                        .frame(width: 22, height: 22)
                        .background(
                            Circle()
                                .fill(Color.white.opacity(0.11))
                        )
                }
                .buttonStyle(.plain)
                .help("取消 (Esc)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            Capsule(style: .circular)
                .fill(VoiceInputTheme.hudSurface)
        )
        .overlay(
            Capsule(style: .circular)
                .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func recordingCapsule(locked: Bool, liveTranscript: String) -> some View {
        let trimmedTranscript = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTranscript.isEmpty {
            compactRecordingPill(locked: locked)
        } else {
            realtimeTranscriptCard(locked: locked, transcript: trimmedTranscript)
        }
    }

    private func compactRecordingPill(locked: Bool) -> some View {
        HStack(spacing: 10) {
            recordingStatusDot
            WaveformBarsView(levels: coordinator.audioLevels)
            if locked {
                lockedControls
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            Capsule(style: .circular)
                .fill(VoiceInputTheme.hudSurface)
        )
        .overlay(
            Capsule(style: .circular)
                .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
        )
    }

    private func realtimeTranscriptCard(locked: Bool, transcript: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                recordingStatusDot
                WaveformBarsView(levels: coordinator.audioLevels)

                Spacer(minLength: 8)

                Text(VoiceInputFormatting.timerString(from: coordinator.recordingDuration))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.55))

                if locked {
                    lockedControls
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 1)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(transcript)
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(Color.white.opacity(0.92))
                            .lineSpacing(3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)

                        Color.clear
                            .frame(height: 1)
                            .id("hud_transcript_tail")
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 9)
                }
                .frame(height: 76)
                .onAppear {
                    proxy.scrollTo("hud_transcript_tail", anchor: .bottom)
                }
                .onChange(of: transcript) { _, _ in
                    proxy.scrollTo("hud_transcript_tail", anchor: .bottom)
                }
            }
        }
        .frame(width: 380)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(VoiceInputTheme.hudSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var recordingStatusDot: some View {
        if coordinator.settings.transcriptionMode == .realtimeWS {
            RealtimeStatusDot(connected: coordinator.isRealtimeConnected)
        } else {
            RecordingPulseDot()
        }
    }

    private var lockedControls: some View {
        HStack(spacing: 6) {
            Button {
                Task { await coordinator.cancelRecording() }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.76))
                    .frame(width: 22, height: 22)
                    .background(
                        Circle()
                            .fill(Color.white.opacity(0.11))
                    )
            }
            .buttonStyle(.plain)
            .help("取消 (Esc)")

            Button {
                Task { await coordinator.stopManualRecording() }
            } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(VoiceInputTheme.hudSurface)
                    .frame(width: 22, height: 22)
                    .background(
                        Circle()
                            .fill(Color.white.opacity(0.95))
                    )
            }
            .buttonStyle(.plain)
            .help("完成")
        }
    }

    // MARK: - Processing State

    private func processingPill(isPolishing: Bool) -> some View {
        HStack(spacing: 7) {
            ProgressView()
                .controlSize(.small)
                .colorScheme(.dark)

            if isPolishing {
                Image(systemName: "sparkles")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.84))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            Capsule(style: .circular)
                .fill(VoiceInputTheme.hudSurface)
        )
        .overlay(
            Capsule(style: .circular)
                .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
        )
    }

    // MARK: - Success State (Minimal Checkmark Morph)

    private func successPill(result: DeliveryOutcome) -> some View {
        let isPasted: Bool
        let tintColor: Color

        switch result {
        case .pasted:
            isPasted = true
            tintColor = VoiceInputTheme.emerald
        case .copiedOnly:
            isPasted = false
            tintColor = Color(red: 56 / 255, green: 189 / 255, blue: 248 / 255)
        }

        return HStack(spacing: 5) {
            if !isPasted {
                Image(systemName: "doc.on.doc.fill")
                    .font(.system(size: 11.5, weight: .semibold))
            }
            Image(systemName: "checkmark")
                .font(.system(size: 13, weight: .bold))
        }
        .foregroundStyle(tintColor)
        .padding(.horizontal, isPasted ? 15 : 13)
        .padding(.vertical, 10)
        .background(
            Capsule(style: .circular)
                .fill(VoiceInputTheme.hudSurface)
        )
        .overlay(
            Capsule(style: .circular)
                .fill(tintColor.opacity(0.14))
        )
        .overlay(
            Capsule(style: .circular)
                .strokeBorder(tintColor.opacity(0.38), lineWidth: 1)
        )
    }

    // MARK: - Error State

    private func errorPill(message: String, canRetry: Bool) -> some View {
        HStack(spacing: 9) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VoiceInputTheme.danger)

            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.92))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 250, alignment: .leading)

            if canRetry {
                Button {
                    Task { await coordinator.retryLastFailed() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(VoiceInputTheme.hudSurface)
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(Color.white.opacity(0.94))
                        )
                }
                .buttonStyle(.plain)
                .help("重试")
            }

            Button {
                coordinator.dismissHUD()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .frame(width: 22, height: 22)
                    .background(
                        Circle()
                            .fill(Color.white.opacity(0.10))
                    )
            }
            .buttonStyle(.plain)
            .help("关闭")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(VoiceInputTheme.hudSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(VoiceInputTheme.danger.opacity(0.38), lineWidth: 1)
        )
    }
}

// MARK: - Subviews

private struct WaveformBarsView: View {
    let levels: [Float]

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(0..<9, id: \.self) { index in
                let raw = index < levels.count ? CGFloat(levels[index]) : 0
                let clamped = min(max(raw, 0), 1)
                let height = 4 + clamped * 16
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.white.opacity(0.45 + clamped * 0.5))
                    .frame(width: 2.5, height: height)
                    .animation(.spring(response: 0.14, dampingFraction: 0.72), value: clamped)
            }
        }
        .frame(height: 22)
    }
}

private struct RecordingPulseDot: View {
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(VoiceInputTheme.danger)
            .frame(width: 7, height: 7)
            .opacity(pulse ? 0.52 : 1.0)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
    }
}

private struct RealtimeStatusDot: View {
    let connected: Bool
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(connected ? VoiceInputTheme.emerald : VoiceInputTheme.warning)
            .frame(width: 7, height: 7)
            .opacity(pulse ? 0.48 : 1.0)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
    }
}
