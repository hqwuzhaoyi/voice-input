import Foundation

/// Output emitted by `HotkeyStateMachine` for a single input event or timer tick.
struct HotkeyOutput: Equatable, Sendable {
    var events: [HotkeyEvent]
    var shouldSuppressEvent: Bool
    var scheduleHoldTimerAfter: TimeInterval?
    var cancelHoldTimer: Bool

    static let empty = HotkeyOutput(
        events: [],
        shouldSuppressEvent: false,
        scheduleHoldTimerAfter: nil,
        cancelHoldTimer: false
    )
}

/// Pure, deterministic state machine for Fn hold-to-talk, double-tap Fn hands-free lock,
/// Esc cancel, and configurable fallback shortcuts.
struct HotkeyStateMachine: Sendable {
    enum ActiveMode: Equatable, Sendable {
        case idle
        case fnHold
        case fnLocked
        case fallbackHold
        case fallbackLocked
    }

    static let fnKeyCode: UInt16 = 63
    static let globeKeyCode: UInt16 = 179
    static let escapeKeyCode: UInt16 = 53
    static let rightOptionKeyCode: UInt16 = 61
    static let rightCommandKeyCode: UInt16 = 54

    // CGEventFlags raw bit values
    static let maskShift: UInt64 = 0x0002_0000
    static let maskControl: UInt64 = 0x0004_0000
    static let maskAlternate: UInt64 = 0x0008_0000
    static let maskCommand: UInt64 = 0x0010_0000
    static let maskSecondaryFn: UInt64 = 0x0080_0000
    static let significantModifierMask: UInt64 = maskShift | maskControl | maskAlternate | maskCommand

    static let fnHoldThreshold: TimeInterval = 0.18
    static let fnDoubleTapMaxTapDuration: TimeInterval = 0.22
    static let fnDoubleTapMaxInterval: TimeInterval = 0.35

    private(set) var settings: AppSettings
    private(set) var activeMode: ActiveMode = .idle
    private(set) var isFnDown: Bool = false
    private var fnPressedAt: TimeInterval?
    private var fnComboAborted: Bool = false
    private var lastShortFnTapAt: TimeInterval?
    private var isFallbackModifierDown: Bool = false
    private var suppressNextEscKeyUp: Bool = false
    private var suppressNextFallbackKeyUpCode: UInt16?

    var isRecordingActive: Bool {
        activeMode != .idle
    }

    init(settings: AppSettings = .default) {
        self.settings = settings
    }

    mutating func updateSettings(_ newSettings: AppSettings) {
        self.settings = newSettings
    }

    mutating func reset() {
        activeMode = .idle
        isFnDown = false
        fnPressedAt = nil
        fnComboAborted = false
        lastShortFnTapAt = nil
        isFallbackModifierDown = false
        suppressNextEscKeyUp = false
        suppressNextFallbackKeyUpCode = nil
    }

    mutating func handleFlagsChanged(
        keyCode: UInt16,
        flags: UInt64,
        at timestamp: TimeInterval
    ) -> HotkeyOutput {
        if keyCode == Self.fnKeyCode || keyCode == Self.globeKeyCode {
            return handleFnFlagsChanged(flags: flags, at: timestamp)
        }

        // Handle Fn release or ignore benign flag ticks while Fn is held.
        if isFnDown {
            if (flags & Self.maskSecondaryFn) == 0 {
                return handleFnFlagsChanged(flags: flags, at: timestamp)
            }
            if (flags & Self.significantModifierMask) == 0 {
                return .empty
            }

            fnComboAborted = true
            lastShortFnTapAt = nil
            if activeMode == .fnHold {
                activeMode = .idle
                return HotkeyOutput(
                    events: [.cancelPressed],
                    shouldSuppressEvent: false,
                    scheduleHoldTimerAfter: nil,
                    cancelHoldTimer: true
                )
            }
            return HotkeyOutput(
                events: [],
                shouldSuppressEvent: false,
                scheduleHoldTimerAfter: nil,
                cancelHoldTimer: true
            )
        }

        // If holding a `.keyCombo` fallback and the user releases its required modifier early, end hold cleanly.
        if activeMode == .fallbackHold,
           case .keyCombo(_, let targetModifiers, _) = settings.fallbackShortcut {
            let requiredMods = targetModifiers & Self.significantModifierMask
            if (flags & requiredMods) != requiredMods {
                activeMode = .idle
                suppressNextFallbackKeyUpCode = nil
                return HotkeyOutput(
                    events: [.holdEnded],
                    shouldSuppressEvent: false,
                    scheduleHoldTimerAfter: nil,
                    cancelHoldTimer: false
                )
            }
        }

        switch settings.fallbackShortcut {
        case .rightOption:
            if keyCode == Self.rightOptionKeyCode {
                return handleFallbackModifier(
                    flags: flags,
                    targetMask: Self.maskAlternate
                )
            }
        case .rightCommand:
            if keyCode == Self.rightCommandKeyCode {
                return handleFallbackModifier(
                    flags: flags,
                    targetMask: Self.maskCommand
                )
            }
        case .none, .keyCombo:
            break
        }

        return .empty
    }

    mutating func handleHoldTimerFired(at timestamp: TimeInterval) -> HotkeyOutput {
        guard isFnDown,
              !fnComboAborted,
              activeMode == .idle,
              settings.enableFnHoldToTalk,
              let pressedAt = fnPressedAt,
              (timestamp - pressedAt) >= (Self.fnHoldThreshold - 0.0001)
        else {
            return .empty
        }

        activeMode = .fnHold
        lastShortFnTapAt = nil
        return HotkeyOutput(
            events: [.holdStarted],
            shouldSuppressEvent: false,
            scheduleHoldTimerAfter: nil,
            cancelHoldTimer: false
        )
    }

    mutating func handleKeyDown(
        keyCode: UInt16,
        flags: UInt64,
        isRepeat: Bool = false,
        at timestamp: TimeInterval
    ) -> HotkeyOutput {
        let activeMods = flags & Self.significantModifierMask

        // Esc cancels any active recording (hold or hands-free lock) and suppresses the key event.
        if keyCode == Self.escapeKeyCode, activeMods == 0, activeMode != .idle {
            if isFnDown {
                fnComboAborted = true
            }
            activeMode = .idle
            lastShortFnTapAt = nil
            suppressNextEscKeyUp = true
            return HotkeyOutput(
                events: [.cancelPressed],
                shouldSuppressEvent: true,
                scheduleHoldTimerAfter: nil,
                cancelHoldTimer: true
            )
        }

        // Any non-Fn key pressed while Fn is down aborts Fn dictation so macOS Fn combos still work.
        if isFnDown {
            fnComboAborted = true
            lastShortFnTapAt = nil
            if activeMode == .fnHold {
                activeMode = .idle
                return HotkeyOutput(
                    events: [.cancelPressed],
                    shouldSuppressEvent: false,
                    scheduleHoldTimerAfter: nil,
                    cancelHoldTimer: true
                )
            }
            return HotkeyOutput(
                events: [],
                shouldSuppressEvent: false,
                scheduleHoldTimerAfter: nil,
                cancelHoldTimer: true
            )
        }

        if case .keyCombo(let targetKeyCode, let targetModifiers, _) = settings.fallbackShortcut,
           keyCode == targetKeyCode,
           activeMods == (targetModifiers & Self.significantModifierMask) {
            if isRepeat {
                return HotkeyOutput(
                    events: [],
                    shouldSuppressEvent: true,
                    scheduleHoldTimerAfter: nil,
                    cancelHoldTimer: false
                )
            }

            switch settings.fallbackMode {
            case .holdToTalk:
                if activeMode == .idle {
                    activeMode = .fallbackHold
                    suppressNextFallbackKeyUpCode = targetKeyCode
                    return HotkeyOutput(
                        events: [.holdStarted],
                        shouldSuppressEvent: true,
                        scheduleHoldTimerAfter: nil,
                        cancelHoldTimer: false
                    )
                }
            case .toggle:
                if activeMode == .idle {
                    activeMode = .fallbackLocked
                    suppressNextFallbackKeyUpCode = targetKeyCode
                    return HotkeyOutput(
                        events: [.handsFreeToggled],
                        shouldSuppressEvent: true,
                        scheduleHoldTimerAfter: nil,
                        cancelHoldTimer: false
                    )
                } else if activeMode == .fallbackLocked {
                    activeMode = .idle
                    suppressNextFallbackKeyUpCode = targetKeyCode
                    return HotkeyOutput(
                        events: [.handsFreeToggled],
                        shouldSuppressEvent: true,
                        scheduleHoldTimerAfter: nil,
                        cancelHoldTimer: false
                    )
                }
            }
        }

        return .empty
    }

    mutating func handleKeyUp(
        keyCode: UInt16,
        flags _: UInt64,
        at _: TimeInterval
    ) -> HotkeyOutput {
        if keyCode == Self.escapeKeyCode, suppressNextEscKeyUp {
            suppressNextEscKeyUp = false
            return HotkeyOutput(
                events: [],
                shouldSuppressEvent: true,
                scheduleHoldTimerAfter: nil,
                cancelHoldTimer: false
            )
        }

        if case .keyCombo(let targetKeyCode, _, _) = settings.fallbackShortcut,
           keyCode == targetKeyCode {
            let shouldSuppress = suppressNextFallbackKeyUpCode == targetKeyCode
            if shouldSuppress {
                suppressNextFallbackKeyUpCode = nil
            }
            if activeMode == .fallbackHold, settings.fallbackMode == .holdToTalk {
                activeMode = .idle
                return HotkeyOutput(
                    events: [.holdEnded],
                    shouldSuppressEvent: true,
                    scheduleHoldTimerAfter: nil,
                    cancelHoldTimer: false
                )
            }
            if shouldSuppress {
                return HotkeyOutput(
                    events: [],
                    shouldSuppressEvent: true,
                    scheduleHoldTimerAfter: nil,
                    cancelHoldTimer: false
                )
            }
        }

        return .empty
    }

    // MARK: - Private Transitions

    private mutating func handleFnFlagsChanged(flags: UInt64, at timestamp: TimeInterval) -> HotkeyOutput {
        let fnEnabled = settings.enableFnHoldToTalk || settings.enableFnDoubleTapLock
        let fnNowDown = (flags & Self.maskSecondaryFn) != 0

        if !isFnDown, fnNowDown {
            guard fnEnabled else {
                return .empty
            }

            isFnDown = true
            fnPressedAt = timestamp

            if (flags & Self.significantModifierMask) != 0 {
                fnComboAborted = true
                return .empty
            }

            fnComboAborted = false
            let shouldScheduleHold = activeMode == .idle && settings.enableFnHoldToTalk
            return HotkeyOutput(
                events: [],
                shouldSuppressEvent: false,
                scheduleHoldTimerAfter: shouldScheduleHold ? Self.fnHoldThreshold : nil,
                cancelHoldTimer: false
            )
        }

        if isFnDown, !fnNowDown {
            let pressedAt = fnPressedAt
            let wasAborted = fnComboAborted
            isFnDown = false
            fnPressedAt = nil
            fnComboAborted = false

            if wasAborted {
                return HotkeyOutput(
                    events: [],
                    shouldSuppressEvent: false,
                    scheduleHoldTimerAfter: nil,
                    cancelHoldTimer: true
                )
            }

            switch activeMode {
            case .fnHold:
                activeMode = .idle
                lastShortFnTapAt = nil
                return HotkeyOutput(
                    events: [.holdEnded],
                    shouldSuppressEvent: false,
                    scheduleHoldTimerAfter: nil,
                    cancelHoldTimer: true
                )

            case .fnLocked:
                if let pressedAt, (timestamp - pressedAt) < Self.fnDoubleTapMaxTapDuration {
                    activeMode = .idle
                    lastShortFnTapAt = nil
                    return HotkeyOutput(
                        events: [.handsFreeToggled],
                        shouldSuppressEvent: false,
                        scheduleHoldTimerAfter: nil,
                        cancelHoldTimer: true
                    )
                }
                return HotkeyOutput(
                    events: [],
                    shouldSuppressEvent: false,
                    scheduleHoldTimerAfter: nil,
                    cancelHoldTimer: true
                )

            case .idle:
                guard fnEnabled else {
                    return HotkeyOutput(
                        events: [],
                        shouldSuppressEvent: false,
                        scheduleHoldTimerAfter: nil,
                        cancelHoldTimer: true
                    )
                }

                if settings.enableFnDoubleTapLock,
                   let pressedAt,
                   (timestamp - pressedAt) < Self.fnDoubleTapMaxTapDuration {
                    if let previousTapAt = lastShortFnTapAt,
                       (pressedAt - previousTapAt) <= Self.fnDoubleTapMaxInterval {
                        lastShortFnTapAt = nil
                        activeMode = .fnLocked
                        return HotkeyOutput(
                            events: [.handsFreeToggled],
                            shouldSuppressEvent: false,
                            scheduleHoldTimerAfter: nil,
                            cancelHoldTimer: true
                        )
                    } else {
                        lastShortFnTapAt = timestamp
                    }
                } else {
                    lastShortFnTapAt = nil
                }

                return HotkeyOutput(
                    events: [],
                    shouldSuppressEvent: false,
                    scheduleHoldTimerAfter: nil,
                    cancelHoldTimer: true
                )

            case .fallbackHold, .fallbackLocked:
                return HotkeyOutput(
                    events: [],
                    shouldSuppressEvent: false,
                    scheduleHoldTimerAfter: nil,
                    cancelHoldTimer: true
                )
            }
        }

        return .empty
    }

    private mutating func handleFallbackModifier(flags: UInt64, targetMask: UInt64) -> HotkeyOutput {
        let isDown = (flags & targetMask) != 0
        let otherMods = flags & (Self.significantModifierMask & ~targetMask)

        if !isFallbackModifierDown, isDown {
            guard otherMods == 0 else { return .empty }
            isFallbackModifierDown = true

            switch settings.fallbackMode {
            case .holdToTalk:
                if activeMode == .idle {
                    activeMode = .fallbackHold
                    return HotkeyOutput(
                        events: [.holdStarted],
                        shouldSuppressEvent: true,
                        scheduleHoldTimerAfter: nil,
                        cancelHoldTimer: false
                    )
                }
            case .toggle:
                if activeMode == .idle {
                    activeMode = .fallbackLocked
                    return HotkeyOutput(
                        events: [.handsFreeToggled],
                        shouldSuppressEvent: true,
                        scheduleHoldTimerAfter: nil,
                        cancelHoldTimer: false
                    )
                } else if activeMode == .fallbackLocked {
                    activeMode = .idle
                    return HotkeyOutput(
                        events: [.handsFreeToggled],
                        shouldSuppressEvent: true,
                        scheduleHoldTimerAfter: nil,
                        cancelHoldTimer: false
                    )
                }
            }
            return .empty
        }

        if isFallbackModifierDown, !isDown {
            isFallbackModifierDown = false
            if activeMode == .fallbackHold, settings.fallbackMode == .holdToTalk {
                activeMode = .idle
                return HotkeyOutput(
                    events: [.holdEnded],
                    shouldSuppressEvent: true,
                    scheduleHoldTimerAfter: nil,
                    cancelHoldTimer: false
                )
            }
        }

        return .empty
    }
}
