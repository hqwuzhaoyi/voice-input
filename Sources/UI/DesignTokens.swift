import SwiftUI
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Visual tokens and reusable micro-interaction primitives for `VoiceInput`.
/// Follows Impeccable ("Operate" mode) restraint: native SF Pro, tabular numerals,
/// SF Symbols only, and crisp hairline borders without decorative gradients.
enum VoiceInputTheme {
    /// Restrained near-black surface for the floating HUD capsule (`#111214`).
    static let hudSurface = Color(red: 17 / 255, green: 18 / 255, blue: 20 / 255)

    /// Crisp 1px HUD outer rim.
    static let hudRim = Color.white.opacity(0.12)

    /// Subtle inner divider / secondary pill fill on dark HUD.
    static let hudSubtleFill = Color.white.opacity(0.08)

    /// Emerald confirmation accent (`#22C55E` / `#10B981` range, restrained).
    static let emerald = Color(red: 34 / 255, green: 197 / 255, blue: 94 / 255)

    /// Crisp error red (`#EF4444`).
    static let danger = Color(red: 239 / 255, green: 68 / 255, blue: 68 / 255)

    /// Amber warning tint (`#F59E0B`).
    static let warning = Color(red: 245 / 255, green: 158 / 255, blue: 11 / 255)

    /// Adaptive hairline border for light/dark native macOS panels.
    static let hairlineBorder = Color.primary.opacity(0.09)

    /// Subtle secondary surface fill for grouped controls in light/dark mode.
    static let subtleSurface = Color.primary.opacity(0.035)

    /// Subtle interactive row hover fill for popover and sidebar rows.
    static let hoverFill = Color.primary.opacity(0.055)
}

enum VoiceInputFormatting {
    /// Formats elapsed seconds as `m:ss` (e.g. `0:04`, `1:23`).
    static func timerString(from duration: TimeInterval) -> String {
        let clamped = max(0, Int(duration.rounded(.down)))
        let minutes = clamped / 60
        let seconds = clamped % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    /// Formats short duration in seconds (e.g. `2.4s`).
    static func compactSeconds(_ duration: TimeInterval) -> String {
        String(format: "%.1fs", max(0, duration))
    }
}

/// Settings navigation sections shared between `AppCoordinator` and `SettingsWindowView`.
enum SettingsTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case general
    case headset
    case gateway
    case vocabularyAndLLM
    case history
    case permissions

    static let primaryTabs: [SettingsTab] = [.general, .headset, .gateway, .vocabularyAndLLM, .history]

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "常规"
        case .headset: return "耳机"
        case .gateway: return "服务"
        case .vocabularyAndLLM: return "润色"
        case .history: return "历史"
        case .permissions: return "权限与诊断"
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .headset: return "airpodspro"
        case .gateway: return "network"
        case .vocabularyAndLLM: return "text.badge.checkmark"
        case .history: return "clock"
        case .permissions: return "checkmark.shield"
        }
    }
}

/// Tactile 1-click Copy button that morphs briefly into an emerald `✓` badge.
struct CopyFeedbackButton: View {
    let textToCopy: String
    var compact: Bool = false
    var label: String = "复制"

    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            #if canImport(AppKit)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(textToCopy, forType: .string)
            #elseif canImport(UIKit)
            UIPasteboard.general.string = textToCopy
            #endif
            withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                copied = true
            }
            resetTask?.cancel()
            resetTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1200))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    copied = false
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: compact ? 10.5 : 11.5, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                if !compact {
                    Text(copied ? "已复制" : label)
                        .font(.system(size: 11.5, weight: .medium))
                }
            }
            .foregroundStyle(copied ? VoiceInputTheme.emerald : .secondary)
            .padding(.horizontal, compact ? 6 : 8)
            .padding(.vertical, compact ? 4 : 4.5)
            .background(
                Capsule(style: .circular)
                    .fill(copied ? VoiceInputTheme.emerald.opacity(0.14) : VoiceInputTheme.subtleSurface)
            )
            .overlay(
                Capsule(style: .circular)
                    .strokeBorder(
                        copied ? VoiceInputTheme.emerald.opacity(0.35) : VoiceInputTheme.hairlineBorder,
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .help(copied ? "已复制到剪贴板" : "复制文本")
        .onDisappear {
            resetTask?.cancel()
        }
    }
}

// MARK: - Shared HUD Motion Primitives

/// 9-band spring audio level equalizer shared across macOS HUD, iOS Dictation view, and iOS Keyboard.
struct VoiceWaveformBarsView: View {
    let levels: [Float]
    var barWidth: CGFloat = 2.5
    var spacing: CGFloat = 3
    var minHeight: CGFloat = 4
    var maxBarDelta: CGFloat = 16

    var body: some View {
        HStack(alignment: .center, spacing: spacing) {
            ForEach(0..<9, id: \.self) { index in
                let raw = index < levels.count ? CGFloat(levels[index]) : 0
                let clamped = min(max(raw, 0), 1)
                let height = minHeight + clamped * maxBarDelta
                RoundedRectangle(cornerRadius: barWidth / 2, style: .continuous)
                    .fill(Color.white.opacity(0.45 + clamped * 0.5))
                    .frame(width: barWidth, height: height)
                    .animation(.spring(response: 0.14, dampingFraction: 0.72), value: clamped)
            }
        }
        .frame(height: minHeight + maxBarDelta + 2)
    }
}

/// Pulsing 7pt recording/connection indicator dot matching the macOS floating HUD.
struct VoicePulseDot: View {
    let color: Color
    var size: CGFloat = 7
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .opacity(pulse ? 0.48 : 1.0)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
    }
}

/// Compact `#111214` obsidian capsule displayed while transcribing or LLM-polishing.
struct VoiceHUDProcessingPill: View {
    let isPolishing: Bool

    var body: some View {
        HStack(spacing: 7) {
            ProgressView()
                .controlSize(.small)
                .tint(.white)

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
}

/// Compact `#111214` emerald checkmark capsule shown briefly after insertion or completion.
struct VoiceHUDSuccessPill: View {
    var autoReturned: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "checkmark")
                .font(.system(size: 13, weight: .bold))
            if autoReturned {
                Image(systemName: "return")
                    .font(.system(size: 11, weight: .semibold))
            }
        }
        .foregroundStyle(VoiceInputTheme.emerald)
        .padding(.horizontal, autoReturned ? 13 : 15)
        .padding(.vertical, 10)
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
                .strokeBorder(VoiceInputTheme.emerald.opacity(0.38), lineWidth: 1)
        )
    }
}
