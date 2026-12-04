import CoreGraphics
import Foundation

/// Monitors global Fn/Globe hold-to-talk, double-tap hands-free lock, Esc cancel,
/// and fallback shortcuts using a `CGEventTap` on a dedicated background `CFRunLoop`.
final class HotkeyMonitorService: HotkeyMonitoringServicing, @unchecked Sendable {
    private let stateLock = NSLock()
    private let timerQueue = DispatchQueue(label: "com.shawn.voiceinput.hotkey.timer", qos: .userInteractive)

    private var stateMachine: HotkeyStateMachine
    private var continuations: [UUID: AsyncStream<HotkeyEvent>.Continuation] = [:]

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private var tapThread: Thread?

    private var holdTimer: DispatchSourceTimer?
    private var holdTimerGeneration: UInt64 = 0

    init(settings: AppSettings = .default) {
        self.stateMachine = HotkeyStateMachine(settings: settings)
    }

    deinit {
        stopSync()
        let activeContinuations: [AsyncStream<HotkeyEvent>.Continuation]
        stateLock.lock()
        activeContinuations = Array(continuations.values)
        continuations.removeAll()
        stateLock.unlock()

        for continuation in activeContinuations {
            continuation.finish()
        }
    }

    var eventStream: AsyncStream<HotkeyEvent> {
        AsyncStream { continuation in
            let id = UUID()
            stateLock.lock()
            continuations[id] = continuation
            stateLock.unlock()

            continuation.onTermination = { [weak self] _ in
                self?.removeContinuation(id: id)
            }
        }
    }

    func start() async throws {
        try startSync()
    }

    func stop() async {
        stopSync()
    }

    func updateConfiguration(_ settings: AppSettings) async {
        stateLock.withLock {
            stateMachine.updateSettings(settings)
        }
    }

    func currentPermissions() async -> PermissionSnapshot {
        SystemPermissions.snapshot()
    }

    // MARK: - Internal Event Handling

    private func startSync() throws {
        let alreadyRunning = stateLock.withLock { eventTap != nil }
        if alreadyRunning {
            return
        }

        guard CGPreflightListenEventAccess() else {
            throw VoiceInputError.inputMonitoringPermissionMissing
        }

        let mask =
            (CGEventMask(1) << CGEventType.flagsChanged.rawValue) |
            (CGEventMask(1) << CGEventType.keyDown.rawValue) |
            (CGEventMask(1) << CGEventType.keyUp.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: Self.eventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            throw VoiceInputError.inputMonitoringPermissionMissing
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            throw VoiceInputError.inputMonitoringPermissionMissing
        }

        let readySemaphore = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self else {
                readySemaphore.signal()
                return
            }

            let runLoop = CFRunLoopGetCurrent()
            let (registeredTap, registeredSource) = self.stateLock.withLock {
                self.tapRunLoop = runLoop
                return (self.eventTap, self.runLoopSource)
            }

            if let registeredSource {
                CFRunLoopAddSource(runLoop, registeredSource, .commonModes)
            }
            if let registeredTap {
                CGEvent.tapEnable(tap: registeredTap, enable: true)
            }
            readySemaphore.signal()
            CFRunLoopRun()
        }
        thread.name = "com.shawn.voiceinput.hotkey-tap"
        thread.qualityOfService = .userInteractive

        stateLock.withLock {
            self.eventTap = tap
            self.runLoopSource = source
            self.tapThread = thread
            self.stateMachine.reset()
        }

        thread.start()
        readySemaphore.wait()
    }

    private func stopSync() {
        let tapToStop: CFMachPort?
        let sourceToRemove: CFRunLoopSource?
        let runLoopToStop: CFRunLoop?

        stateLock.lock()
        cancelHoldTimerLocked()
        tapToStop = eventTap
        sourceToRemove = runLoopSource
        runLoopToStop = tapRunLoop
        eventTap = nil
        runLoopSource = nil
        tapRunLoop = nil
        tapThread = nil
        stateMachine.reset()
        stateLock.unlock()

        if let tapToStop {
            CGEvent.tapEnable(tap: tapToStop, enable: false)
            CFMachPortInvalidate(tapToStop)
        }
        if let runLoopToStop {
            if let sourceToRemove {
                CFRunLoopRemoveSource(runLoopToStop, sourceToRemove, .commonModes)
            }
            CFRunLoopStop(runLoopToStop)
        }
    }

    private func removeContinuation(id: UUID) {
        stateLock.lock()
        continuations.removeValue(forKey: id)
        stateLock.unlock()
    }

    private func broadcast(_ events: [HotkeyEvent]) {
        guard !events.isEmpty else { return }
        stateLock.lock()
        let targets = Array(continuations.values)
        stateLock.unlock()

        for event in events {
            for continuation in targets {
                continuation.yield(event)
            }
        }
    }

    private func handleTapEvent(
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            stateLock.lock()
            let tap = eventTap
            stateLock.unlock()
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags.rawValue
        let now = ProcessInfo.processInfo.systemUptime

        let output: HotkeyOutput
        stateLock.lock()
        switch type {
        case .flagsChanged:
            output = stateMachine.handleFlagsChanged(keyCode: keyCode, flags: flags, at: now)
        case .keyDown:
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            output = stateMachine.handleKeyDown(keyCode: keyCode, flags: flags, isRepeat: isRepeat, at: now)
        case .keyUp:
            output = stateMachine.handleKeyUp(keyCode: keyCode, flags: flags, at: now)
        default:
            output = .empty
        }

        if output.cancelHoldTimer {
            cancelHoldTimerLocked()
        }
        if let delay = output.scheduleHoldTimerAfter {
            scheduleHoldTimerLocked(after: delay)
        }
        stateLock.unlock()

        broadcast(output.events)

        if output.shouldSuppressEvent {
            return nil
        }
        return Unmanaged.passUnretained(event)
    }

    private func scheduleHoldTimerLocked(after delay: TimeInterval) {
        cancelHoldTimerLocked()
        holdTimerGeneration &+= 1
        let expectedGeneration = holdTimerGeneration

        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + delay)
        timer.setEventHandler { [weak self] in
            self?.handleHoldTimer(expectedGeneration: expectedGeneration)
        }
        holdTimer = timer
        timer.resume()
    }

    private func cancelHoldTimerLocked() {
        holdTimerGeneration &+= 1
        holdTimer?.cancel()
        holdTimer = nil
    }

    private func handleHoldTimer(expectedGeneration: UInt64) {
        let now = ProcessInfo.processInfo.systemUptime

        stateLock.lock()
        guard holdTimerGeneration == expectedGeneration else {
            stateLock.unlock()
            return
        }
        holdTimer?.cancel()
        holdTimer = nil
        let output = stateMachine.handleHoldTimerFired(at: now)
        stateLock.unlock()

        broadcast(output.events)
    }

    private static let eventTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else {
            return Unmanaged.passUnretained(event)
        }
        let service = Unmanaged<HotkeyMonitorService>.fromOpaque(userInfo).takeUnretainedValue()
        return service.handleTapEvent(type: type, event: event)
    }
}
