import SwiftUI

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
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(textToCopy, forType: .string)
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
