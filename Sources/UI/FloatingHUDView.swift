import SwiftUI

/// Floating dark HUD capsule rendered inside `FloatingHUDController`'s non-activating `NSPanel`.
/// Designed in restrained `#111214` with crisp `white.opacity(0.12)` 1px rim and tactile spring transitions.
struct FloatingHUDView: View {
    let coordinator: AppCoordinator

    private var hasLiveTranscript: Bool {
        if case .recording(_, _, let liveTranscript) = coordinator.hudState {
            return !liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return false
    }

    var body: some View {
        Group {
            switch coordinator.hudState {
            case .idle:
                EmptyView()

            case .recording(let locked, _, let liveTranscript):
                recordingCapsule(locked: locked, liveTranscript: liveTranscript)
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))

            case .transcribing:
                processingPill(label: "转写中…")
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))

            case .polishing:
                processingPill(label: "AI 润色中…")
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))

            case .success(let result, let preview):
                successPill(result: result, preview: preview)
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))

            case .error(let message, let canRetry):
                errorPill(message: message, canRetry: canRetry)
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: coordinator.hudState)
        .padding(14) // Margin for soft drop shadow inside borderless panel
        .fixedSize()
    }

    // MARK: - Recording State

    private func recordingCapsule(locked: Bool, liveTranscript: String) -> some View {
        let trimmedTranscript = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let cornerRadius: CGFloat = trimmedTranscript.isEmpty ? 22 : 16

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 7) {
                    if coordinator.settings.transcriptionMode == .realtimeWS {
                        RealtimeStatusDot(connected: coordinator.isRealtimeConnected)
                    } else {
                        Circle()
                            .fill(VoiceInputTheme.danger)
                            .frame(width: 7, height: 7)
                    }

                    Text(triggerBadgeLabel(locked: locked))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.86))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(VoiceInputTheme.hudSubtleFill)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                )

                WaveformBarsView(levels: coordinator.audioLevels)

                Text(VoiceInputFormatting.timerString(from: coordinator.recordingDuration))
                    .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.84))
                    .frame(minWidth: 34, alignment: .trailing)

                if locked {
                    HStack(spacing: 6) {
                        Button {
                            Task { await coordinator.cancelRecording() }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(Color.white.opacity(0.78))
                                .frame(width: 24, height: 24)
                                .background(
                                    Circle()
                                        .fill(Color.white.opacity(0.10))
                                )
                        }
                        .buttonStyle(.plain)
                        .help("取消录音 (Esc)")

                        Button {
                            Task { await coordinator.stopManualRecording() }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10.5, weight: .bold))
                                Text("完成")
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                            .foregroundStyle(VoiceInputTheme.hudSurface)
                            .padding(.horizontal, 10)
                            .frame(height: 24)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(Color.white.opacity(0.95))
                            )
                        }
                        .buttonStyle(.plain)
                        .help("停止并转写")
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if !trimmedTranscript.isEmpty {
                Rectangle()
                    .fill(Color.white.opacity(0.09))
                    .frame(height: 1)

                Text(trimmedTranscript)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineSpacing(3)
                    .lineLimit(3)
                    .truncationMode(.head)
                    .frame(maxWidth: 360, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(VoiceInputTheme.hudSurface.opacity(0.95))
        )
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.36), radius: 14, x: 0, y: 6)
    }

    // MARK: - Processing State

    private func processingPill(label: String) -> some View {
        HStack(spacing: 9) {
            ProgressView()
                .controlSize(.small)
                .colorScheme(.dark)

            Text(label)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.92))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(
            Capsule(style: .continuous)
                .fill(VoiceInputTheme.hudSurface.opacity(0.95))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.36), radius: 14, x: 0, y: 6)
    }

    // MARK: - Success State (Spinner -> ✓ Badge Morph)

    private func successPill(result: DeliveryOutcome, preview: String) -> some View {
        let isPasted: Bool
        let badgeTitle: String
        let badgeColor: Color

        switch result {
        case .pasted:
            isPasted = true
            badgeTitle = "已粘贴"
            badgeColor = VoiceInputTheme.emerald
        case .copiedOnly:
            isPasted = false
            badgeTitle = "已复制"
            badgeColor = Color(red: 56 / 255, green: 189 / 255, blue: 248 / 255)
        }

        let cleanPreview = preview
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return HStack(spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: isPasted ? "checkmark" : "doc.on.doc.fill")
                    .font(.system(size: 10.5, weight: .bold))
                Text(badgeTitle)
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(badgeColor)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule(style: .continuous)
                    .fill(badgeColor.opacity(0.16))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(badgeColor.opacity(0.35), lineWidth: 1)
            )

            if !cleanPreview.isEmpty {
                Text(cleanPreview)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.78))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 230, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            Capsule(style: .continuous)
                .fill(VoiceInputTheme.hudSurface.opacity(0.95))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.36), radius: 14, x: 0, y: 6)
    }

    // MARK: - Error State

    private func errorPill(message: String, canRetry: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VoiceInputTheme.danger)

            Text(message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.92))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 260, alignment: .leading)

            if canRetry {
                Button {
                    Task { await coordinator.retryLastFailed() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("重试")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(VoiceInputTheme.hudSurface)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.white.opacity(0.94))
                    )
                }
                .buttonStyle(.plain)
            }

            Button {
                coordinator.dismissHUD()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .bold))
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
                .fill(VoiceInputTheme.hudSurface.opacity(0.96))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(VoiceInputTheme.danger.opacity(0.38), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.38), radius: 14, x: 0, y: 6)
    }

    // MARK: - Helpers

    private func triggerBadgeLabel(locked: Bool) -> String {
        if locked {
            return "锁定中"
        }
        if coordinator.settings.enableFnHoldToTalk {
            return "Fn"
        }
        if coordinator.settings.fallbackShortcut != .none {
            return coordinator.settings.fallbackShortcut.displayLabel
        }
        return "录音中"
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
