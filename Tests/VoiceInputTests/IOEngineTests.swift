import AppKit
import XCTest
@testable import VoiceInput

final class IOEngineTests: XCTestCase {
    // MARK: - WAVEncoder Tests

    func testWAVEncoderBuildsValid44ByteRIFFHeaderAndPayload() {
        let pcmSamples = Data([0x01, 0x02, 0xFE, 0xFF, 0x10, 0x00, 0x20, 0x00])
        let wav = WAVEncoder.encodePCM16(pcmData: pcmSamples, sampleRate: 16_000, channels: 1)

        XCTAssertEqual(wav.count, 44 + pcmSamples.count)
        XCTAssertEqual(String(data: wav.subdata(in: 0..<4), encoding: .ascii), "RIFF")
        XCTAssertEqual(readUInt32LE(wav, offset: 4), UInt32(36 + pcmSamples.count))
        XCTAssertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav.subdata(in: 12..<16), encoding: .ascii), "fmt ")
        XCTAssertEqual(readUInt32LE(wav, offset: 16), 16) // PCM subchunk size
        XCTAssertEqual(readUInt16LE(wav, offset: 20), 1)  // AudioFormat = PCM
        XCTAssertEqual(readUInt16LE(wav, offset: 22), 1)  // Channels
        XCTAssertEqual(readUInt32LE(wav, offset: 24), 16_000) // SampleRate
        XCTAssertEqual(readUInt32LE(wav, offset: 28), 32_000) // ByteRate = 16000 * 1 * 2
        XCTAssertEqual(readUInt16LE(wav, offset: 32), 2)      // BlockAlign = 1 * 2
        XCTAssertEqual(readUInt16LE(wav, offset: 34), 16)     // BitsPerSample
        XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .ascii), "data")
        XCTAssertEqual(readUInt32LE(wav, offset: 40), UInt32(pcmSamples.count))
        XCTAssertEqual(wav.subdata(in: 44..<wav.count), pcmSamples)
    }

    func testWAVEncoderStereo24kHeader() {
        let pcm = Data(repeating: 0xAA, count: 120)
        let wav = WAVEncoder.encodePCM16(pcmData: pcm, sampleRate: 24_000, channels: 2)

        XCTAssertEqual(wav.count, 164)
        XCTAssertEqual(readUInt16LE(wav, offset: 22), 2)
        XCTAssertEqual(readUInt32LE(wav, offset: 24), 24_000)
        XCTAssertEqual(readUInt32LE(wav, offset: 28), 96_000) // 24000 * 2 * 2
        XCTAssertEqual(readUInt16LE(wav, offset: 32), 4)      // 2 * 2
        XCTAssertEqual(readUInt32LE(wav, offset: 40), 120)
    }

    // MARK: - HotkeyStateMachine Tests

    func testFnHoldToTalkThresholdAndRelease() {
        var sm = HotkeyStateMachine(settings: .default)

        // Fn press at t=1.0
        let down = sm.handleFlagsChanged(
            keyCode: HotkeyStateMachine.fnKeyCode,
            flags: HotkeyStateMachine.maskSecondaryFn,
            at: 1.00
        )
        XCTAssertTrue(down.events.isEmpty)
        XCTAssertEqual(down.scheduleHoldTimerAfter, HotkeyStateMachine.fnHoldThreshold)
        XCTAssertFalse(sm.isRecordingActive)

        // Early timer check before 0.18s does not start hold
        let tooEarly = sm.handleHoldTimerFired(at: 1.10)
        XCTAssertTrue(tooEarly.events.isEmpty)
        XCTAssertFalse(sm.isRecordingActive)

        // Hold threshold reached at t=1.18
        let holdStart = sm.handleHoldTimerFired(at: 1.18)
        XCTAssertEqual(holdStart.events, [.holdStarted])
        XCTAssertEqual(sm.activeMode, .fnHold)

        // Fn release emits holdEnded
        let up = sm.handleFlagsChanged(
            keyCode: HotkeyStateMachine.fnKeyCode,
            flags: 0,
            at: 1.75
        )
        XCTAssertEqual(up.events, [.holdEnded])
        XCTAssertTrue(up.cancelHoldTimer)
        XCTAssertEqual(sm.activeMode, .idle)
    }

    func testFnComboAbortsBeforeAndDuringHold() {
        var sm = HotkeyStateMachine(settings: .default)

        // Case 1: Fn+F11 before 0.18s threshold
        _ = sm.handleFlagsChanged(
            keyCode: HotkeyStateMachine.fnKeyCode,
            flags: HotkeyStateMachine.maskSecondaryFn,
            at: 0.00
        )
        let f11Down = sm.handleKeyDown(
            keyCode: 103, // F11
            flags: HotkeyStateMachine.maskSecondaryFn,
            at: 0.05
        )
        XCTAssertTrue(f11Down.events.isEmpty)
        XCTAssertFalse(f11Down.shouldSuppressEvent)
        XCTAssertTrue(f11Down.cancelHoldTimer)

        // Timer firing at 0.18s must be ignored
        let timerAfterAbort = sm.handleHoldTimerFired(at: 0.18)
        XCTAssertTrue(timerAfterAbort.events.isEmpty)
        XCTAssertEqual(sm.activeMode, .idle)

        // Releasing Fn after combo must not emit or suppress
        let fnUp = sm.handleFlagsChanged(keyCode: HotkeyStateMachine.fnKeyCode, flags: 0, at: 0.25)
        XCTAssertTrue(fnUp.events.isEmpty)
        XCTAssertFalse(fnUp.shouldSuppressEvent)

        // Case 2: Fn held >= 0.18s, then Delete/Arrow pressed -> cancels hold without suppressing key
        _ = sm.handleFlagsChanged(
            keyCode: HotkeyStateMachine.fnKeyCode,
            flags: HotkeyStateMachine.maskSecondaryFn,
            at: 1.00
        )
        let started = sm.handleHoldTimerFired(at: 1.18)
        XCTAssertEqual(started.events, [.holdStarted])

        let arrowDown = sm.handleKeyDown(
            keyCode: 123, // Left Arrow
            flags: HotkeyStateMachine.maskSecondaryFn,
            at: 1.40
        )
        XCTAssertEqual(arrowDown.events, [.cancelPressed])
        XCTAssertFalse(arrowDown.shouldSuppressEvent)
        XCTAssertEqual(sm.activeMode, .idle)

        let fnUpAfterCancel = sm.handleFlagsChanged(keyCode: HotkeyStateMachine.fnKeyCode, flags: 0, at: 1.50)
        XCTAssertTrue(fnUpAfterCancel.events.isEmpty)
    }

    func testGlobeKeyCodeAndSpuriousFlagsChangedWhileFnHeld() {
        var sm = HotkeyStateMachine(settings: .default)

        // Apple Silicon Globe keyCode 179 hold & release
        let down = sm.handleFlagsChanged(
            keyCode: HotkeyStateMachine.globeKeyCode,
            flags: HotkeyStateMachine.maskSecondaryFn,
            at: 0.00
        )
        XCTAssertFalse(down.shouldSuppressEvent)
        XCTAssertEqual(down.scheduleHoldTimerAfter, HotkeyStateMachine.fnHoldThreshold)

        let holdStart = sm.handleHoldTimerFired(at: 0.18)
        XCTAssertEqual(holdStart.events, [.holdStarted])
        XCTAssertEqual(sm.activeMode, .fnHold)

        // Benign flagsChanged with no significant modifiers and maskSecondaryFn still set must NOT abort
        let benignTick = sm.handleFlagsChanged(
            keyCode: 0,
            flags: HotkeyStateMachine.maskSecondaryFn,
            at: 0.40
        )
        XCTAssertTrue(benignTick.events.isEmpty)
        XCTAssertEqual(sm.activeMode, .fnHold)

        // Fn release arriving even with a different keyCode (when maskSecondaryFn clears) emits holdEnded
        let releaseByMask = sm.handleFlagsChanged(
            keyCode: 0,
            flags: 0,
            at: 0.90
        )
        XCTAssertEqual(releaseByMask.events, [.holdEnded])
        XCTAssertFalse(releaseByMask.shouldSuppressEvent)
        XCTAssertEqual(sm.activeMode, .idle)
    }

    func testFnDoubleTapHandsFreeLockAndSingleTapUnlock() {
        var sm = HotkeyStateMachine(settings: .default)

        // Tap 1: 0.00 -> 0.09 (< 0.22s)
        _ = sm.handleFlagsChanged(
            keyCode: HotkeyStateMachine.fnKeyCode,
            flags: HotkeyStateMachine.maskSecondaryFn,
            at: 0.00
        )
        let tap1Up = sm.handleFlagsChanged(keyCode: HotkeyStateMachine.fnKeyCode, flags: 0, at: 0.09)
        XCTAssertTrue(tap1Up.events.isEmpty)
        XCTAssertEqual(sm.activeMode, .idle)

        // Tap 2: 0.20 -> 0.29 (gap 0.11s <= 0.35s) -> locks hands-free
        _ = sm.handleFlagsChanged(
            keyCode: HotkeyStateMachine.fnKeyCode,
            flags: HotkeyStateMachine.maskSecondaryFn,
            at: 0.20
        )
        let tap2Up = sm.handleFlagsChanged(keyCode: HotkeyStateMachine.fnKeyCode, flags: 0, at: 0.29)
        XCTAssertEqual(tap2Up.events, [.handsFreeToggled])
        XCTAssertEqual(sm.activeMode, .fnLocked)

        // Single short Fn tap while locked stops hands-free
        _ = sm.handleFlagsChanged(
            keyCode: HotkeyStateMachine.fnKeyCode,
            flags: HotkeyStateMachine.maskSecondaryFn,
            at: 2.00
        )
        let tap3Up = sm.handleFlagsChanged(keyCode: HotkeyStateMachine.fnKeyCode, flags: 0, at: 2.08)
        XCTAssertEqual(tap3Up.events, [.handsFreeToggled])
        XCTAssertEqual(sm.activeMode, .idle)

        // Slow gap (> 0.35s) should not lock
        _ = sm.handleFlagsChanged(
            keyCode: HotkeyStateMachine.fnKeyCode,
            flags: HotkeyStateMachine.maskSecondaryFn,
            at: 3.00
        )
        _ = sm.handleFlagsChanged(keyCode: HotkeyStateMachine.fnKeyCode, flags: 0, at: 3.08)
        _ = sm.handleFlagsChanged(
            keyCode: HotkeyStateMachine.fnKeyCode,
            flags: HotkeyStateMachine.maskSecondaryFn,
            at: 3.55
        )
        let lateTapUp = sm.handleFlagsChanged(keyCode: HotkeyStateMachine.fnKeyCode, flags: 0, at: 3.63)
        XCTAssertTrue(lateTapUp.events.isEmpty)
        XCTAssertEqual(sm.activeMode, .idle)
    }

    func testEscapeCancelsActiveRecordingAndSuppressesEvent() {
        var sm = HotkeyStateMachine(settings: .default)

        // Idle Esc does nothing and is not suppressed
        let idleEsc = sm.handleKeyDown(keyCode: HotkeyStateMachine.escapeKeyCode, flags: 0, at: 0.0)
        XCTAssertTrue(idleEsc.events.isEmpty)
        XCTAssertFalse(idleEsc.shouldSuppressEvent)

        // Lock via double-tap Fn
        _ = sm.handleFlagsChanged(keyCode: HotkeyStateMachine.fnKeyCode, flags: HotkeyStateMachine.maskSecondaryFn, at: 1.00)
        _ = sm.handleFlagsChanged(keyCode: HotkeyStateMachine.fnKeyCode, flags: 0, at: 1.08)
        _ = sm.handleFlagsChanged(keyCode: HotkeyStateMachine.fnKeyCode, flags: HotkeyStateMachine.maskSecondaryFn, at: 1.20)
        _ = sm.handleFlagsChanged(keyCode: HotkeyStateMachine.fnKeyCode, flags: 0, at: 1.28)
        XCTAssertEqual(sm.activeMode, .fnLocked)

        // Esc cancels and suppresses keyDown + matching keyUp
        let escDown = sm.handleKeyDown(keyCode: HotkeyStateMachine.escapeKeyCode, flags: 0, at: 1.80)
        XCTAssertEqual(escDown.events, [.cancelPressed])
        XCTAssertTrue(escDown.shouldSuppressEvent)
        XCTAssertEqual(sm.activeMode, .idle)

        let escUp = sm.handleKeyUp(keyCode: HotkeyStateMachine.escapeKeyCode, flags: 0, at: 1.85)
        XCTAssertTrue(escUp.events.isEmpty)
        XCTAssertTrue(escUp.shouldSuppressEvent)
    }

    func testFallbackRightOptionHoldAndToggleModes() {
        // Hold-to-talk mode
        var holdSettings = AppSettings.default
        holdSettings.fallbackShortcut = .rightOption
        holdSettings.fallbackMode = .holdToTalk

        var sm = HotkeyStateMachine(settings: holdSettings)
        let optDown = sm.handleFlagsChanged(
            keyCode: HotkeyStateMachine.rightOptionKeyCode,
            flags: HotkeyStateMachine.maskAlternate,
            at: 0.1
        )
        XCTAssertEqual(optDown.events, [.holdStarted])
        XCTAssertEqual(sm.activeMode, .fallbackHold)

        let optUp = sm.handleFlagsChanged(
            keyCode: HotkeyStateMachine.rightOptionKeyCode,
            flags: 0,
            at: 0.9
        )
        XCTAssertEqual(optUp.events, [.holdEnded])
        XCTAssertEqual(sm.activeMode, .idle)

        // Toggle mode
        var toggleSettings = AppSettings.default
        toggleSettings.fallbackShortcut = .rightOption
        toggleSettings.fallbackMode = .toggle
        sm.updateSettings(toggleSettings)

        let toggleStart = sm.handleFlagsChanged(
            keyCode: HotkeyStateMachine.rightOptionKeyCode,
            flags: HotkeyStateMachine.maskAlternate,
            at: 1.0
        )
        XCTAssertEqual(toggleStart.events, [.handsFreeToggled])
        XCTAssertEqual(sm.activeMode, .fallbackLocked)

        let toggleRelease1 = sm.handleFlagsChanged(
            keyCode: HotkeyStateMachine.rightOptionKeyCode,
            flags: 0,
            at: 1.1
        )
        XCTAssertTrue(toggleRelease1.events.isEmpty)
        XCTAssertEqual(sm.activeMode, .fallbackLocked)

        let toggleStop = sm.handleFlagsChanged(
            keyCode: HotkeyStateMachine.rightOptionKeyCode,
            flags: HotkeyStateMachine.maskAlternate,
            at: 2.0
        )
        XCTAssertEqual(toggleStop.events, [.handsFreeToggled])
        XCTAssertEqual(sm.activeMode, .idle)
    }

    func testFallbackKeyComboHoldAndToggle() {
        var settings = AppSettings.default
        settings.fallbackShortcut = .keyCombo(
            keyCode: 49, // Space
            modifiers: HotkeyStateMachine.maskAlternate,
            displayLabel: "⌥Space"
        )
        settings.fallbackMode = .holdToTalk

        var sm = HotkeyStateMachine(settings: settings)

        let down = sm.handleKeyDown(keyCode: 49, flags: HotkeyStateMachine.maskAlternate, at: 0.1)
        XCTAssertEqual(down.events, [.holdStarted])
        XCTAssertTrue(down.shouldSuppressEvent)

        // Key auto-repeat stays silent and suppressed
        let repeatDown = sm.handleKeyDown(
            keyCode: 49,
            flags: HotkeyStateMachine.maskAlternate,
            isRepeat: true,
            at: 0.2
        )
        XCTAssertTrue(repeatDown.events.isEmpty)
        XCTAssertTrue(repeatDown.shouldSuppressEvent)

        let up = sm.handleKeyUp(keyCode: 49, flags: HotkeyStateMachine.maskAlternate, at: 0.5)
        XCTAssertEqual(up.events, [.holdEnded])
        XCTAssertTrue(up.shouldSuppressEvent)
        XCTAssertEqual(sm.activeMode, .idle)

        // Switch to toggle mode
        settings.fallbackMode = .toggle
        sm.updateSettings(settings)

        let toggleOn = sm.handleKeyDown(keyCode: 49, flags: HotkeyStateMachine.maskAlternate, at: 1.0)
        XCTAssertEqual(toggleOn.events, [.handsFreeToggled])
        XCTAssertEqual(sm.activeMode, .fallbackLocked)

        let toggleOnUp = sm.handleKeyUp(keyCode: 49, flags: HotkeyStateMachine.maskAlternate, at: 1.1)
        XCTAssertTrue(toggleOnUp.events.isEmpty)
        XCTAssertTrue(toggleOnUp.shouldSuppressEvent)

        let toggleOff = sm.handleKeyDown(keyCode: 49, flags: HotkeyStateMachine.maskAlternate, at: 2.0)
        XCTAssertEqual(toggleOff.events, [.handsFreeToggled])
        XCTAssertEqual(sm.activeMode, .idle)
    }

    // MARK: - PasteboardSnapshot Tests

    @MainActor
    func testPasteboardSnapshotCaptureAndRestore() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        let customType = NSPasteboard.PasteboardType("com.shawn.voiceinput.test-binary")
        let binaryPayload = Data([0xDE, 0xAD, 0xBE, 0xEF])

        let item = NSPasteboardItem()
        item.setString("original clipboard text", forType: .string)
        item.setData(binaryPayload, forType: customType)

        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([item]))

        let snapshot = PasteboardSnapshot.capture(from: pasteboard)
        XCTAssertEqual(snapshot.items.count, 1)

        // Simulate overwriting clipboard for Cmd+V paste
        pasteboard.clearContents()
        pasteboard.setString("transcribed speech", forType: .string)
        XCTAssertEqual(pasteboard.string(forType: .string), "transcribed speech")
        XCTAssertNil(pasteboard.data(forType: customType))

        // Restore snapshot
        snapshot.restore(to: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "original clipboard text")
        XCTAssertEqual(pasteboard.data(forType: customType), binaryPayload)

        // Empty pasteboard snapshot restores to empty
        pasteboard.clearContents()
        let emptySnapshot = PasteboardSnapshot.capture(from: pasteboard)
        XCTAssertTrue(emptySnapshot.items.isEmpty)

        pasteboard.setString("temp", forType: .string)
        emptySnapshot.restore(to: pasteboard)
        XCTAssertNil(pasteboard.string(forType: .string))
    }

    // MARK: - Binary Readers

    private func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        let b0 = UInt16(data[offset])
        let b1 = UInt16(data[offset + 1]) << 8
        return b0 | b1
    }

    private func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        let b0 = UInt32(data[offset])
        let b1 = UInt32(data[offset + 1]) << 8
        let b2 = UInt32(data[offset + 2]) << 16
        let b3 = UInt32(data[offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }
}
