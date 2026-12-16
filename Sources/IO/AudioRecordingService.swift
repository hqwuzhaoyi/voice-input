import Accelerate
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import os

/// Captures microphone audio via a live shared `InputKeeper` IOProc (when available) or `AVAudioEngine`,
/// emits ~30 Hz level frames and 24 kHz PCM16 chunks, and returns a 16 kHz mono 16-bit PCM WAV payload on stop.
final class AudioRecordingService: AudioRecordingServicing, @unchecked Sendable {
    private static let maxPCM16kBytes = 24 * 1024 * 1024
    private static let chunkBytes24k = 4_800 // ~100 ms at 24 kHz mono Int16 (48,000 B/s)
    private static let levelEmitInterval: TimeInterval = 1.0 / 30.0
    static let minimumRecordingDuration: TimeInterval = 0.25
    static let bluetoothStopTailDelay: TimeInterval = 0.35
    static let localMicStopTailDelay: TimeInterval = 0.18
    static let trailingSilenceDuration: TimeInterval = 0.16

    private let lock = NSLock()
    private let sharedInputKeeper: (any LiveInputCaptureSharing)?
    private let fallbackPreparationHandler: (@Sendable () async -> Void)?
    private let engineDriverFactory: @Sendable () -> any AudioEngineDriving
    private let deviceIDResolver: @Sendable (String?) -> AudioDeviceID
    private let deviceTransportTypeResolver: @Sendable (AudioDeviceID) -> UInt32?
    private let deviceNameResolver: @Sendable (AudioDeviceID) -> String?
    private let micAuthorizationProvider: @Sendable () async -> Bool
    private let badDeviceRetryDelay: TimeInterval
    private let firstFrameWatchdogDelay: TimeInterval
    private let engineLifecycleQueue = DispatchQueue(label: "com.shawn.voiceinput.audio.engineLifecycle", qos: .userInteractive)
    private var levelContinuations: [UUID: AsyncStream<AudioLevelFrame>.Continuation] = [:]
    private var chunkContinuations: [UUID: AsyncStream<AudioPCMChunk>.Continuation] = [:]
    private var activeSession: (any ActiveCaptureSession)?
    private var startGeneration: UInt64 = 0
    private var capturePathDescription: String = ""
    private var startDiagnosticsSummary: String = ""
    private var stopDiagnosticsSummary: String = ""
    private var activeStopTailDelay: TimeInterval = 0

    init(
        sharedInputKeeper: (any LiveInputCaptureSharing)? = nil,
        fallbackPreparationHandler: (@Sendable () async -> Void)? = nil,
        engineDriverFactory: @escaping @Sendable () -> any AudioEngineDriving = { LiveAVAudioEngineDriver() },
        deviceIDResolver: @escaping @Sendable (String?) -> AudioDeviceID = { AudioRecordingService.resolveTargetDeviceID(deviceUID: $0) },
        deviceTransportTypeResolver: @escaping @Sendable (AudioDeviceID) -> UInt32? = { AudioRecordingService.transportType(for: $0) },
        deviceNameResolver: @escaping @Sendable (AudioDeviceID) -> String? = { AudioRecordingService.deviceName(for: $0) },
        micAuthorizationProvider: @escaping @Sendable () async -> Bool = { await AudioRecordingService.ensureMicrophonePermission() },
        badDeviceRetryDelay: TimeInterval = 0.20,
        firstFrameWatchdogDelay: TimeInterval = 0.80
    ) {
        self.sharedInputKeeper = sharedInputKeeper
        self.fallbackPreparationHandler = fallbackPreparationHandler
        self.engineDriverFactory = engineDriverFactory
        self.deviceIDResolver = deviceIDResolver
        self.deviceTransportTypeResolver = deviceTransportTypeResolver
        self.deviceNameResolver = deviceNameResolver
        self.micAuthorizationProvider = micAuthorizationProvider
        self.badDeviceRetryDelay = badDeviceRetryDelay
        self.firstFrameWatchdogDelay = firstFrameWatchdogDelay
    }

    var lastCapturePathDescription: String {
        let (session, cached) = lock.withLock { (activeSession, capturePathDescription) }
        return session?.pathDescription ?? cached
    }

    var lastStartDiagnosticsSummary: String {
        lock.withLock { startDiagnosticsSummary }
    }

    var lastStopDiagnosticsSummary: String {
        lock.withLock { stopDiagnosticsSummary }
    }

    var recommendedStopTailDelay: TimeInterval {
        lock.withLock { activeStopTailDelay }
    }

    func prefersMediaPauseBeforeStart(deviceUID: String?) -> Bool {
        let targetDeviceID = deviceIDResolver(deviceUID)
        guard targetDeviceID != 0 else { return false }

        // Airband keeps Bluetooth HFP prewarmed on a dedicated IOProc, so starting dictation
        // will not trigger a jarring A2DP -> HFP profile switch.
        if let keeper = sharedInputKeeper,
           keeper.isHolding,
           keeper.currentHeldDeviceID == targetDeviceID {
            return false
        }

        switch deviceTransportTypeResolver(targetDeviceID) {
        case kAudioDeviceTransportTypeBluetooth,
             kAudioDeviceTransportTypeBluetoothLE:
            return true
        default:
            return false
        }
    }

    deinit {
        let session: (any ActiveCaptureSession)?
        let levelValues: [AsyncStream<AudioLevelFrame>.Continuation]
        let chunkValues: [AsyncStream<AudioPCMChunk>.Continuation]
        lock.lock()
        session = activeSession
        activeSession = nil
        activeStopTailDelay = 0
        levelValues = Array(levelContinuations.values)
        chunkValues = Array(chunkContinuations.values)
        levelContinuations.removeAll()
        chunkContinuations.removeAll()
        lock.unlock()

        deactivateSystemInputMuteHandling()
        session?.stopAndReset(discardBuffers: true)
        for continuation in levelValues {
            continuation.finish()
        }
        for continuation in chunkValues {
            continuation.finish()
        }
    }

    var audioLevelStream: AsyncStream<AudioLevelFrame> {
        AsyncStream { continuation in
            let id = UUID()
            lock.lock()
            levelContinuations[id] = continuation
            lock.unlock()

            continuation.onTermination = { [weak self] _ in
                self?.removeLevelContinuation(id: id)
            }
        }
    }

    var pcmChunkStream: AsyncStream<AudioPCMChunk> {
        AsyncStream { continuation in
            let id = UUID()
            lock.lock()
            chunkContinuations[id] = continuation
            lock.unlock()

            continuation.onTermination = { [weak self] _ in
                self?.removeChunkContinuation(id: id)
            }
        }
    }

    func availableInputDevices() async -> [AudioDeviceInfo] {
        Self.queryInputDevices()
    }

    func startRecording(deviceUID: String?) async throws {
        guard await micAuthorizationProvider() else {
            throw VoiceInputError.microphonePermissionDenied
        }

        let myGen = lock.withLock { () -> UInt64 in
            startGeneration &+= 1
            stopDiagnosticsSummary = ""
            startDiagnosticsSummary = ""
            return startGeneration
        }

        // Tear down any lingering session before starting a new capture.
        let previousSession = takeActiveSession()
        previousSession?.stopAndReset(discardBuffers: true)
        setActiveStopTailDelay(0)

        let onLevelFrame: @Sendable (AudioLevelFrame) -> Void = { [weak self] frame in
            self?.broadcastLevelFrame(frame)
        }
        let onPCMChunk: @Sendable (AudioPCMChunk) -> Void = { [weak self] chunk in
            self?.broadcastPCMChunk(chunk)
        }

        let resolveBegin = ProcessInfo.processInfo.systemUptime
        var targetDeviceID = deviceIDResolver(deviceUID)
        var transportType = targetDeviceID != 0 ? deviceTransportTypeResolver(targetDeviceID) : nil
        var tailDelay = Self.stopTailDelay(forTransportType: transportType)
        var deviceLabel = targetDeviceID != 0 ? (deviceNameResolver(targetDeviceID) ?? "Device#\(targetDeviceID)") : "None"
        var transportLabel = Self.transportDescription(for: transportType)
        let resolveMs = Self.elapsedMilliseconds(since: resolveBegin)

        var fallbackReason: String?
        let fallbackBegin = ProcessInfo.processInfo.systemUptime

        if let keeper = sharedInputKeeper {
            if targetDeviceID == 0 {
                fallbackReason = "noTargetDevice"
            } else if !keeper.isHolding {
                fallbackReason = "keeperNotHolding"
            } else if keeper.currentHeldDeviceID != targetDeviceID {
                fallbackReason = "deviceMismatch(\(keeper.currentHeldDeviceID)!=\(targetDeviceID))"
            } else if let asbd = keeper.currentInputStreamFormat(for: targetDeviceID) {
                do {
                    let sharedSession = try SharedCoreAudioCaptureSession(
                        keeper: keeper,
                        deviceID: targetDeviceID,
                        asbd: asbd,
                        onLevelFrame: onLevelFrame,
                        onPCMChunk: onPCMChunk
                    )
                    guard isCurrentStartGeneration(myGen) else {
                        throw CancellationError()
                    }
                    setActiveSession(sharedSession)
                    do {
                        try sharedSession.start()
                        guard isCurrentStartGeneration(myGen) else {
                            clearActiveSessionIfMatching(sharedSession)
                            sharedSession.stopAndReset(discardBuffers: true)
                            throw CancellationError()
                        }
                        let muteBegin = ProcessInfo.processInfo.systemUptime
                        activateSystemInputMuteHandling()
                        let muteMs = Self.elapsedMilliseconds(since: muteBegin)
                        let keeperAttachMs = Self.elapsedMilliseconds(since: fallbackBegin)
                        setCapturePathDescription(sharedSession.pathDescription)
                        setActiveStopTailDelay(tailDelay)
                        setStartDiagnosticsSummary(
                            "设备=\(deviceLabel)(\(transportLabel)), 分段[resolve=\(resolveMs)ms, keeperAttach=\(keeperAttachMs)ms, mute=\(muteMs)ms]"
                        )
                        return
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        clearActiveSessionIfMatching(sharedSession)
                        sharedSession.stopAndReset(discardBuffers: true)
                        fallbackReason = "SharedCoreAudioCapture start failed: \(error.localizedDescription)"
                        AirbandEventLog.shared.log(
                            "SharedCoreAudioCapture start failed (\(error.localizedDescription)); falling back to AVAudioEngine"
                        )
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    fallbackReason = "SharedCoreAudioCapture init failed: \(error.localizedDescription)"
                    AirbandEventLog.shared.log(
                        "SharedCoreAudioCapture init failed (\(error.localizedDescription)); falling back to AVAudioEngine"
                    )
                }
            } else {
                fallbackReason = "noStreamFormat"
            }
        }

        if let handler = fallbackPreparationHandler {
            await handler()
        }
        if let keeper = sharedInputKeeper, keeper.isHolding {
            await runOnLifecycleQueue {
                keeper.stopHolding()
            }
        }
        let keeperFallbackMs = Self.elapsedMilliseconds(since: fallbackBegin)

        guard isCurrentStartGeneration(myGen) else {
            throw CancellationError()
        }

        let driverFactory = engineDriverFactory
        let watchdogDelay = firstFrameWatchdogDelay
        var totalEngineInitMs = 0
        var totalEngineStartMs = 0
        var retryNote: String?

        for attempt in 0..<2 {
            guard isCurrentStartGeneration(myGen) else {
                throw CancellationError()
            }

            let initBegin = ProcessInfo.processInfo.systemUptime
            let engineSession: AVAudioEngineCaptureSession
            do {
                engineSession = try await runOnLifecycleQueue {
                    try AVAudioEngineCaptureSession(
                        deviceUID: deviceUID,
                        driverFactory: driverFactory,
                        firstFrameWatchdogDelay: watchdogDelay,
                        onLevelFrame: onLevelFrame,
                        onPCMChunk: onPCMChunk
                    )
                }
                totalEngineInitMs += Self.elapsedMilliseconds(since: initBegin)
            } catch {
                totalEngineInitMs += Self.elapsedMilliseconds(since: initBegin)
                if attempt == 0 && Self.isBadDeviceError(error) {
                    retryNote = "560227702"
                    AirbandEventLog.shared.log(
                        "AVAudioEngine init hit kAudioHardwareBadDeviceError (560227702); retrying after \(Int((badDeviceRetryDelay * 1000).rounded()))ms"
                    )
                    if badDeviceRetryDelay > 0 {
                        try await Task.sleep(nanoseconds: UInt64(badDeviceRetryDelay * 1_000_000_000))
                    }
                    targetDeviceID = deviceIDResolver(deviceUID)
                    transportType = targetDeviceID != 0 ? deviceTransportTypeResolver(targetDeviceID) : nil
                    tailDelay = Self.stopTailDelay(forTransportType: transportType)
                    deviceLabel = targetDeviceID != 0 ? (deviceNameResolver(targetDeviceID) ?? "Device#\(targetDeviceID)") : "None"
                    transportLabel = Self.transportDescription(for: transportType)
                    continue
                }
                setStartDiagnosticsSummary(
                    Self.formatStartDiagnosticsSummary(
                        deviceLabel: deviceLabel,
                        transportLabel: transportLabel,
                        resolveMs: resolveMs,
                        keeperFallbackMs: keeperFallbackMs,
                        engineInitMs: totalEngineInitMs,
                        engineStartMs: totalEngineStartMs,
                        muteMs: 0,
                        fallbackReason: fallbackReason,
                        retryNote: retryNote
                    )
                )
                throw Self.normalizeBadDeviceErrorIfNeeded(error)
            }

            guard isCurrentStartGeneration(myGen) else {
                await runOnLifecycleQueue {
                    engineSession.stopAndReset(discardBuffers: true)
                }
                throw CancellationError()
            }

            let startBegin = ProcessInfo.processInfo.systemUptime
            do {
                try await runOnLifecycleQueue {
                    try engineSession.start()
                }
                totalEngineStartMs += Self.elapsedMilliseconds(since: startBegin)
            } catch {
                totalEngineStartMs += Self.elapsedMilliseconds(since: startBegin)
                await runOnLifecycleQueue {
                    engineSession.stopAndReset(discardBuffers: true)
                }
                if attempt == 0 && Self.isBadDeviceError(error) {
                    retryNote = "560227702"
                    AirbandEventLog.shared.log(
                        "AVAudioEngine start hit kAudioHardwareBadDeviceError (560227702); rebuilding after \(Int((badDeviceRetryDelay * 1000).rounded()))ms"
                    )
                    if badDeviceRetryDelay > 0 {
                        try await Task.sleep(nanoseconds: UInt64(badDeviceRetryDelay * 1_000_000_000))
                    }
                    targetDeviceID = deviceIDResolver(deviceUID)
                    transportType = targetDeviceID != 0 ? deviceTransportTypeResolver(targetDeviceID) : nil
                    tailDelay = Self.stopTailDelay(forTransportType: transportType)
                    deviceLabel = targetDeviceID != 0 ? (deviceNameResolver(targetDeviceID) ?? "Device#\(targetDeviceID)") : "None"
                    transportLabel = Self.transportDescription(for: transportType)
                    continue
                }
                setStartDiagnosticsSummary(
                    Self.formatStartDiagnosticsSummary(
                        deviceLabel: deviceLabel,
                        transportLabel: transportLabel,
                        resolveMs: resolveMs,
                        keeperFallbackMs: keeperFallbackMs,
                        engineInitMs: totalEngineInitMs,
                        engineStartMs: totalEngineStartMs,
                        muteMs: 0,
                        fallbackReason: fallbackReason,
                        retryNote: retryNote
                    )
                )
                throw Self.normalizeBadDeviceErrorIfNeeded(error)
            }

            guard isCurrentStartGeneration(myGen) else {
                await runOnLifecycleQueue {
                    engineSession.stopAndReset(discardBuffers: true)
                }
                throw CancellationError()
            }

            setActiveSession(engineSession)
            let muteBegin = ProcessInfo.processInfo.systemUptime
            activateSystemInputMuteHandling()
            let muteMs = Self.elapsedMilliseconds(since: muteBegin)
            setCapturePathDescription(engineSession.pathDescription)
            setActiveStopTailDelay(tailDelay)
            setStartDiagnosticsSummary(
                Self.formatStartDiagnosticsSummary(
                    deviceLabel: deviceLabel,
                    transportLabel: transportLabel,
                    resolveMs: resolveMs,
                    keeperFallbackMs: keeperFallbackMs,
                    engineInitMs: totalEngineInitMs,
                    engineStartMs: totalEngineStartMs,
                    muteMs: muteMs,
                    fallbackReason: fallbackReason,
                    retryNote: retryNote
                )
            )
            return
        }
    }

    func stopRecording() async throws -> RecordingResult {
        defer {
            setActiveStopTailDelay(0)
            deactivateSystemInputMuteHandling()
        }
        guard let session = takeActiveSession() else {
            setStopDiagnosticsSummary(AudioCaptureDiagnostics(engineRunningAtStop: false).summaryString)
            throw VoiceInputError.emptyAudioData
        }

        let captured = session.stopAndFlush()
        setCapturePathDescription(session.pathDescription)
        setStopDiagnosticsSummary(captured.diagnostics.summaryString)
        if let remaining24k = captured.remaining24kChunk {
            broadcastPCMChunk(remaining24k)
        }

        let audioDuration = Double(captured.pcm16kData.count) / Double(16_000 * MemoryLayout<Int16>.size)
        if captured.pcm16kData.isEmpty {
            if captured.elapsedDuration < Self.minimumRecordingDuration {
                throw VoiceInputError.recordingTooShort
            }
            throw VoiceInputError.emptyAudioData
        }

        guard audioDuration >= Self.minimumRecordingDuration else {
            throw VoiceInputError.recordingTooShort
        }

        var paddedPCM16k = captured.pcm16kData
        let trailingSilenceByteCount = Int((Self.trailingSilenceDuration * 16_000.0).rounded()) * MemoryLayout<Int16>.size
        if trailingSilenceByteCount > 0 {
            paddedPCM16k.append(Data(count: trailingSilenceByteCount))
        }

        let wavData = WAVEncoder.encodePCM16(
            pcmData: paddedPCM16k,
            sampleRate: 16_000,
            channels: 1
        )
        return RecordingResult(
            wavData: wavData,
            duration: audioDuration,
            sampleRate: 16_000,
            byteCount: wavData.count
        )
    }

    func cancelRecording() async {
        let session = lock.withLock { () -> (any ActiveCaptureSession)? in
            startGeneration &+= 1
            let current = activeSession
            activeSession = nil
            activeStopTailDelay = 0
            return current
        }
        deactivateSystemInputMuteHandling()
        session?.stopAndReset(discardBuffers: true)
    }

    private func activateSystemInputMuteHandling() {
        if #available(macOS 14.0, *) {
            if AVAudioApplication.shared.isInputMuted {
                try? AVAudioApplication.shared.setInputMuted(false)
            }
            try? AVAudioApplication.shared.setInputMuteStateChangeHandler { _ in
                true
            }
        }
    }

    private func deactivateSystemInputMuteHandling() {
        if #available(macOS 14.0, *) {
            try? AVAudioApplication.shared.setInputMuteStateChangeHandler(nil)
        }
    }

    private func takeActiveSession() -> (any ActiveCaptureSession)? {
        lock.withLock {
            let session = activeSession
            activeSession = nil
            return session
        }
    }

    private func setActiveSession(_ session: any ActiveCaptureSession) {
        lock.withLock {
            activeSession = session
        }
    }

    private func clearActiveSessionIfMatching(_ session: any ActiveCaptureSession) {
        lock.withLock {
            if let current = activeSession, current === session {
                activeSession = nil
            }
        }
    }

    private func setCapturePathDescription(_ description: String) {
        lock.withLock {
            capturePathDescription = description
        }
    }

    private func setStartDiagnosticsSummary(_ summary: String) {
        lock.withLock {
            startDiagnosticsSummary = summary
        }
    }

    private func setStopDiagnosticsSummary(_ summary: String) {
        lock.withLock {
            stopDiagnosticsSummary = summary
        }
    }

    private func isCurrentStartGeneration(_ generation: UInt64) -> Bool {
        lock.withLock { startGeneration == generation }
    }

    private func setActiveStopTailDelay(_ delay: TimeInterval) {
        lock.withLock {
            activeStopTailDelay = delay
        }
    }

    private func runOnLifecycleQueue<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            engineLifecycleQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func runOnLifecycleQueue(
        _ work: @escaping @Sendable () -> Void
    ) async {
        await withCheckedContinuation { continuation in
            engineLifecycleQueue.async {
                work()
                continuation.resume()
            }
        }
    }

    private static func elapsedMilliseconds(since startUptime: TimeInterval) -> Int {
        Int(((ProcessInfo.processInfo.systemUptime - startUptime) * 1000).rounded())
    }

    private static func formatStartDiagnosticsSummary(
        deviceLabel: String,
        transportLabel: String,
        resolveMs: Int,
        keeperFallbackMs: Int,
        engineInitMs: Int,
        engineStartMs: Int,
        muteMs: Int,
        fallbackReason: String?,
        retryNote: String?
    ) -> String {
        var parts = [
            "设备=\(deviceLabel)(\(transportLabel))",
            "分段[resolve=\(resolveMs)ms, keeperFallback=\(keeperFallbackMs)ms, engineInit=\(engineInitMs)ms, engineStart=\(engineStartMs)ms, mute=\(muteMs)ms]"
        ]
        if let fallbackReason, !fallbackReason.isEmpty {
            parts.append("回退=\(fallbackReason)")
        }
        if let retryNote, !retryNote.isEmpty {
            parts.append("重试=\(retryNote)")
        }
        return parts.joined(separator: ", ")
    }

    static func isBadDeviceError(_ error: Error) -> Bool {
        if let voiceError = error as? VoiceInputError,
           case .audioEngineFailure(let detail) = voiceError,
           detail.contains("560227702") || detail.contains("!dev") {
            return true
        }
        let nsError = error as NSError
        return nsError.code == Int(kAudioHardwareBadDeviceError)
    }

    static func normalizeBadDeviceErrorIfNeeded(_ error: Error) -> Error {
        if isBadDeviceError(error) {
            return VoiceInputError.audioEngineFailure(
                "音频设备暂时不可用（设备句柄失效 560227702），可能正在切换蓝牙音频链路，请稍候重试或切换麦克风。"
            )
        }
        if let voiceError = error as? VoiceInputError {
            return voiceError
        }
        return VoiceInputError.audioEngineFailure(error.localizedDescription)
    }

    static func transportDescription(for transportType: UInt32?) -> String {
        guard let transportType else { return "Unknown" }
        switch transportType {
        case kAudioDeviceTransportTypeBluetooth:
            return "Bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE:
            return "BluetoothLE"
        case kAudioDeviceTransportTypeBuiltIn:
            return "Built-in"
        case kAudioDeviceTransportTypeUSB:
            return "USB"
        case kAudioDeviceTransportTypeVirtual:
            return "Virtual"
        case kAudioDeviceTransportTypeAggregate:
            return "Aggregate"
        case kAudioDeviceTransportTypeAirPlay:
            return "AirPlay"
        default:
            return String(format: "0x%08x", transportType)
        }
    }

    static func stopTailDelay(forTransportType transportType: UInt32?) -> TimeInterval {
        switch transportType {
        case kAudioDeviceTransportTypeBluetooth,
             kAudioDeviceTransportTypeBluetoothLE:
            return bluetoothStopTailDelay
        default:
            return localMicStopTailDelay
        }
    }

    private static func transportType(for deviceID: AudioDeviceID) -> UInt32? {
        guard deviceID != 0 else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transportType: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transportType)
        return status == noErr ? transportType : nil
    }

    static func deviceName(for deviceID: AudioDeviceID) -> String? {
        guard deviceID != 0 else { return nil }
        return stringProperty(deviceID: deviceID, selector: kAudioObjectPropertyName)
    }

    static func isDeviceAlive(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &alive)
        return status == noErr && alive != 0
    }

    private static func resolveTargetDeviceID(deviceUID: String?) -> AudioDeviceID {
        if let deviceUID, !deviceUID.isEmpty {
            return audioDeviceID(forUID: deviceUID) ?? 0
        }
        let defaultID = defaultInputDeviceID()
        guard defaultID != 0,
              isDeviceAlive(defaultID),
              inputChannelCount(for: defaultID) > 0
        else {
            return 0
        }
        return defaultID
    }

    private static func ensureMicrophonePermission() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            return await SystemPermissions.requestMicrophoneAccess()
        }
        return status == .authorized
    }

    // MARK: - Stream Broadcast Helpers

    private func removeLevelContinuation(id: UUID) {
        lock.lock()
        levelContinuations.removeValue(forKey: id)
        lock.unlock()
    }

    private func removeChunkContinuation(id: UUID) {
        lock.lock()
        chunkContinuations.removeValue(forKey: id)
        lock.unlock()
    }

    private func broadcastLevelFrame(_ frame: AudioLevelFrame) {
        lock.lock()
        let continuations = Array(levelContinuations.values)
        lock.unlock()
        for continuation in continuations {
            continuation.yield(frame)
        }
    }

    private func broadcastPCMChunk(_ chunk: AudioPCMChunk) {
        lock.lock()
        let continuations = Array(chunkContinuations.values)
        lock.unlock()
        for continuation in continuations {
            continuation.yield(chunk)
        }
    }

    // MARK: - CoreAudio Device Enumeration

    private static func queryInputDevices() -> [AudioDeviceInfo] {
        let defaultInputID = defaultInputDeviceID()
        let allDevices = allAudioDeviceIDs()

        var devices: [AudioDeviceInfo] = []
        devices.reserveCapacity(allDevices.count)

        for deviceID in allDevices {
            guard inputChannelCount(for: deviceID) > 0,
                  let uid = stringProperty(deviceID: deviceID, selector: kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(deviceID: deviceID, selector: kAudioObjectPropertyName)
            else {
                continue
            }

            devices.append(
                AudioDeviceInfo(
                    uid: uid,
                    name: name,
                    isDefault: deviceID == defaultInputID
                )
            )
        }

        return devices.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault {
                return lhs.isDefault
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private static func audioDeviceID(forUID targetUID: String) -> AudioDeviceID? {
        for deviceID in allAudioDeviceIDs() {
            if isDeviceAlive(deviceID),
               inputChannelCount(for: deviceID) > 0,
               stringProperty(deviceID: deviceID, selector: kAudioDevicePropertyDeviceUID) == targetUID {
                return deviceID
            }
        }
        return nil
    }

    private static func defaultInputDeviceID() -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return status == noErr ? deviceID : 0
    }

    private static func allAudioDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        )
        guard sizeStatus == noErr, dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        let dataStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        )
        guard dataStatus == noErr else { return [] }
        return deviceIDs
    }

    private static func inputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard sizeStatus == noErr, dataSize >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return 0
        }

        let rawMemory = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawMemory.deallocate() }

        let dataStatus = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawMemory)
        guard dataStatus == noErr else { return 0 }

        let bufferList = rawMemory.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanagedValue: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &unmanagedValue)
        guard status == noErr, let cfString = unmanagedValue?.takeRetainedValue() else {
            return nil
        }
        return cfString as String
    }
}

// MARK: - Capture Sessions & Shared Audio Processing

final class EngineObserverToken: @unchecked Sendable {
    private let lock = NSLock()
    private var invalidateAction: (@Sendable () -> Void)?

    init(invalidateAction: @escaping @Sendable () -> Void) {
        self.invalidateAction = invalidateAction
    }

    func invalidate() {
        let action: (@Sendable () -> Void)? = lock.withLock {
            let current = invalidateAction
            invalidateAction = nil
            return current
        }
        action?()
    }

    deinit {
        invalidate()
    }
}

protocol AudioEngineDriving: AnyObject, Sendable {
    var isRunning: Bool { get }
    var currentInputFormat: AVAudioFormat { get }
    func setInputDevice(uid: String) throws
    func installInputTap(bufferSize: AVAudioFrameCount, handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void)
    func removeInputTap()
    func prepareAndStart() throws
    func stopAndReset()
    func observeConfigurationChange(_ handler: @escaping @Sendable () -> Void) -> EngineObserverToken
}

final class LiveAVAudioEngineDriver: AudioEngineDriving, @unchecked Sendable {
    private final class NotificationTokenBox: @unchecked Sendable {
        let token: NSObjectProtocol

        init(_ token: NSObjectProtocol) {
            self.token = token
        }
    }

    private let engine = AVAudioEngine()

    var isRunning: Bool {
        engine.isRunning
    }

    var currentInputFormat: AVAudioFormat {
        engine.inputNode.outputFormat(forBus: 0)
    }

    func setInputDevice(uid: String) throws {
        guard let deviceID = AudioRecordingService.deviceIDLookup(uid: uid) else {
            throw VoiceInputError.audioEngineFailure("未找到指定的麦克风设备。")
        }
        guard let audioUnit = engine.inputNode.audioUnit else {
            throw VoiceInputError.audioEngineFailure("无法访问音频输入设备。")
        }
        var mutableDeviceID = deviceID
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &mutableDeviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else {
            throw VoiceInputError.audioEngineFailure("切换麦克风设备失败（错误码 \(status)）。")
        }
    }

    func installInputTap(bufferSize: AVAudioFrameCount, handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        // Passing `format: nil` follows the live hardware stream format and avoids locking into a stale pre-start rate.
        engine.inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: nil) { buffer, _ in
            handler(buffer)
        }
    }

    func removeInputTap() {
        engine.inputNode.removeTap(onBus: 0)
    }

    func prepareAndStart() throws {
        engine.prepare()
        try engine.start()
    }

    func stopAndReset() {
        engine.stop()
        engine.reset()
    }

    func observeConfigurationChange(_ handler: @escaping @Sendable () -> Void) -> EngineObserverToken {
        let token = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { _ in
            handler()
        }
        let box = NotificationTokenBox(token)
        return EngineObserverToken {
            NotificationCenter.default.removeObserver(box.token)
        }
    }
}

private protocol ActiveCaptureSession: AnyObject, Sendable {
    var pathDescription: String { get }
    func start() throws
    func stopAndFlush() -> AudioCaptureProcessor.StopResult
    func stopAndReset(discardBuffers: Bool)
}

enum CoreAudioBufferCopy {
    static func makePCMBuffer(
        from inInputData: UnsafePointer<AudioBufferList>,
        format: AVAudioFormat,
        asbd: AudioStreamBasicDescription
    ) -> AVAudioPCMBuffer? {
        guard asbd.mBytesPerFrame > 0 else { return nil }

        let srcBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        guard let firstBuffer = srcBuffers.first, firstBuffer.mDataByteSize > 0 else { return nil }

        let frameCount = firstBuffer.mDataByteSize / asbd.mBytesPerFrame
        guard frameCount > 0 else { return nil }

        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return nil
        }
        // Setting frameLength first populates `mDataByteSize` in `mutableAudioBufferList`.
        pcmBuffer.frameLength = frameCount

        let dstBuffers = UnsafeMutableAudioBufferListPointer(pcmBuffer.mutableAudioBufferList)
        guard !dstBuffers.isEmpty, srcBuffers.count >= dstBuffers.count else {
            return nil
        }

        for index in 0..<dstBuffers.count {
            guard let srcData = srcBuffers[index].mData,
                  let dstData = dstBuffers[index].mData
            else {
                return nil
            }
            let copyBytes = min(Int(srcBuffers[index].mDataByteSize), Int(dstBuffers[index].mDataByteSize))
            guard copyBytes > 0 else { return nil }
            memcpy(dstData, srcData, copyBytes)
            dstBuffers[index].mDataByteSize = UInt32(copyBytes)
        }

        return pcmBuffer
    }
}

struct AudioFormatSignature: Equatable, Sendable {
    var sampleRate: Double
    var channelCount: AVAudioChannelCount
    var commonFormat: AVAudioCommonFormat
    var isInterleaved: Bool

    init(format: AVAudioFormat) {
        self.sampleRate = format.sampleRate
        self.channelCount = format.channelCount
        self.commonFormat = format.commonFormat
        self.isInterleaved = format.isInterleaved
    }
}

struct AudioCaptureDiagnostics: Equatable, Sendable {
    var callbackCount: Int = 0
    var inputFrameCount: Int = 0
    var convertErrorCount: Int = 0
    var converterRebuildCount: Int = 0
    var configChangeCount: Int = 0
    var watchdogRecoveryCount: Int = 0
    var engineRunningAtStop: Bool = true
    var lastErrorDescription: String?

    var summaryString: String {
        var base = "callbacks=\(callbackCount), frames=\(inputFrameCount), convErr=\(convertErrorCount), configChanges=\(configChangeCount), running=\(engineRunningAtStop)"
        if watchdogRecoveryCount > 0 {
            base += ", watchdog=\(watchdogRecoveryCount)"
        }
        return base
    }
}

final class AudioCaptureProcessor: @unchecked Sendable {
    struct StopResult {
        var pcm16kData: Data
        var remaining24kChunk: AudioPCMChunk?
        var elapsedDuration: TimeInterval
        var diagnostics: AudioCaptureDiagnostics
    }

    private final class SingleUseBufferBox: @unchecked Sendable {
        var buffer: AVAudioPCMBuffer?

        init(_ buffer: AVAudioPCMBuffer) {
            self.buffer = buffer
        }
    }

    private let stateLock = NSLock()
    private let format24k: AVAudioFormat
    private let format16k: AVAudioFormat
    private let converterErrorInjector: (@Sendable () -> Bool)?

    private var inputFormat: AVAudioFormat
    private var inputSignature: AudioFormatSignature
    private var converter24k: AVAudioConverter
    private var converter16k: AVAudioConverter
    private var spectrumAnalyzer: SpectrumAnalyzer

    private let onLevelFrame: @Sendable (AudioLevelFrame) -> Void
    private let onPCMChunk: @Sendable (AudioPCMChunk) -> Void

    private var isStopped = false
    private var startedUptime: TimeInterval = 0
    private var lastLevelEmittedUptime: TimeInterval = 0
    private var pending24kData = Data()
    private var pcm16kData = Data()
    private var diagnostics = AudioCaptureDiagnostics()

    init(
        inputFormat: AVAudioFormat,
        onLevelFrame: @escaping @Sendable (AudioLevelFrame) -> Void,
        onPCMChunk: @escaping @Sendable (AudioPCMChunk) -> Void,
        converterErrorInjector: (@Sendable () -> Bool)? = nil
    ) throws {
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw VoiceInputError.audioEngineFailure("当前输入设备音频格式无效。")
        }

        guard let format24k = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 24_000,
            channels: 1,
            interleaved: true
        ),
              let format16k = AVAudioFormat(
                  commonFormat: .pcmFormatInt16,
                  sampleRate: 16_000,
                  channels: 1,
                  interleaved: true
              )
        else {
            throw VoiceInputError.audioEngineFailure("无法创建目标 PCM 音频格式。")
        }

        let (converter24k, converter16k) = try Self.makeConverters(
            from: inputFormat,
            format24k: format24k,
            format16k: format16k
        )

        self.inputFormat = inputFormat
        self.inputSignature = AudioFormatSignature(format: inputFormat)
        self.format24k = format24k
        self.format16k = format16k
        self.converter24k = converter24k
        self.converter16k = converter16k
        self.spectrumAnalyzer = SpectrumAnalyzer(sampleRate: inputFormat.sampleRate)
        self.onLevelFrame = onLevelFrame
        self.onPCMChunk = onPCMChunk
        self.converterErrorInjector = converterErrorInjector
    }

    var currentInputFormat: AVAudioFormat {
        stateLock.withLock { inputFormat }
    }

    var callbackCount: Int {
        stateLock.withLock { diagnostics.callbackCount }
    }

    var inputFrameCount: Int {
        stateLock.withLock { diagnostics.inputFrameCount }
    }

    var currentDiagnostics: AudioCaptureDiagnostics {
        stateLock.withLock { diagnostics }
    }

    static func formatRateTag(_ sampleRate: Double) -> String {
        let khz = sampleRate / 1000.0
        if abs(khz.rounded() - khz) < 0.05 {
            return "\(Int(khz.rounded()))kHz"
        }
        return String(format: "%.1fkHz", khz)
    }

    func prepareForStart() {
        stateLock.withLock {
            startedUptime = 0
            lastLevelEmittedUptime = 0
            isStopped = false
        }
    }

    func markStarted() {
        stateLock.withLock {
            if !isStopped {
                startedUptime = ProcessInfo.processInfo.systemUptime
            }
        }
    }

    @discardableResult
    func rebuildConvertersIfNeeded(for format: AVAudioFormat) -> Bool {
        stateLock.withLock {
            rebuildConvertersLocked(for: format)
        }
    }

    func recordConfigChange() {
        stateLock.withLock {
            diagnostics.configChangeCount += 1
        }
    }

    func recordWatchdogRecovery() {
        stateLock.withLock {
            diagnostics.watchdogRecoveryCount += 1
        }
    }

    func stopAndFlush(engineRunningAtStop: Bool = true) -> StopResult {
        stateLock.lock()
        isStopped = true
        diagnostics.engineRunningAtStop = engineRunningAtStop
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = startedUptime > 0 ? max(0, now - startedUptime) : 0

        if !pending24kData.isEmpty || !pcm16kData.isEmpty {
            if let tail24k = flushConverter(converter24k, outputFormat: format24k) {
                pending24kData.append(tail24k)
            }
            if let tail16k = flushConverter(converter16k, outputFormat: format16k) {
                let remainingCapacity = AudioRecordingService.maxPCM16kBytesStorage - pcm16kData.count
                if remainingCapacity > 0 {
                    pcm16kData.append(tail16k.prefix(remainingCapacity))
                }
            }
        }

        let remaining24k = pending24kData.isEmpty ? nil : AudioPCMChunk(pcm16Data: pending24kData, sampleRate: 24_000)
        pending24kData.removeAll(keepingCapacity: false)
        let result16k = pcm16kData
        pcm16kData.removeAll(keepingCapacity: false)
        let capturedDiagnostics = diagnostics
        stateLock.unlock()

        return StopResult(
            pcm16kData: result16k,
            remaining24kChunk: remaining24k,
            elapsedDuration: elapsed,
            diagnostics: capturedDiagnostics
        )
    }

    func markStopped(discardBuffers: Bool) {
        stateLock.lock()
        isStopped = true
        if discardBuffers {
            pending24kData.removeAll(keepingCapacity: false)
            pcm16kData.removeAll(keepingCapacity: false)
        }
        stateLock.unlock()
    }

    func processIncomingBuffer(_ buffer: AVAudioPCMBuffer) {
        var chunks24kToEmit: [AudioPCMChunk] = []
        var levelFrameToEmit: AudioLevelFrame?

        stateLock.lock()
        guard !isStopped else {
            stateLock.unlock()
            return
        }

        diagnostics.callbackCount += 1
        diagnostics.inputFrameCount += Int(buffer.frameLength)
        guard buffer.frameLength > 0 else {
            stateLock.unlock()
            return
        }

        if AudioFormatSignature(format: buffer.format) != inputSignature {
            _ = rebuildConvertersLocked(for: buffer.format)
        }

        if let data24k = convertBuffer(buffer, using: converter24k, outputFormat: format24k) {
            pending24kData.append(data24k)
            while pending24kData.count >= AudioRecordingService.chunkBytes24kStorage {
                let slice = Data(pending24kData.prefix(AudioRecordingService.chunkBytes24kStorage))
                pending24kData.removeFirst(AudioRecordingService.chunkBytes24kStorage)
                chunks24kToEmit.append(AudioPCMChunk(pcm16Data: slice, sampleRate: 24_000))
            }
        }

        if let data16k = convertBuffer(buffer, using: converter16k, outputFormat: format16k) {
            let remainingCapacity = AudioRecordingService.maxPCM16kBytesStorage - pcm16kData.count
            if remainingCapacity > 0 {
                pcm16kData.append(data16k.prefix(remainingCapacity))
            }
        }

        let now = ProcessInfo.processInfo.systemUptime
        if lastLevelEmittedUptime == 0 || (now - lastLevelEmittedUptime) >= AudioRecordingService.levelEmitIntervalStorage {
            lastLevelEmittedUptime = now
            let duration = startedUptime > 0 ? max(0, now - startedUptime) : 0
            levelFrameToEmit = spectrumAnalyzer.analyze(buffer: buffer, duration: duration)
        }
        stateLock.unlock()

        for chunk in chunks24kToEmit {
            onPCMChunk(chunk)
        }
        if let frame = levelFrameToEmit {
            onLevelFrame(frame)
        }
    }

    private func rebuildConvertersLocked(for format: AVAudioFormat) -> Bool {
        guard format.sampleRate > 0, format.channelCount > 0 else {
            return false
        }
        let incoming = AudioFormatSignature(format: format)
        guard incoming != inputSignature else {
            return false
        }
        guard let (new24k, new16k) = try? Self.makeConverters(
            from: format,
            format24k: format24k,
            format16k: format16k
        ) else {
            diagnostics.convertErrorCount += 1
            diagnostics.lastErrorDescription = "重建重采样转换器失败(\(format.sampleRate)Hz/\(format.channelCount)ch)"
            return false
        }
        inputFormat = format
        inputSignature = incoming
        converter24k = new24k
        converter16k = new16k
        spectrumAnalyzer = SpectrumAnalyzer(sampleRate: format.sampleRate)
        diagnostics.converterRebuildCount += 1
        return true
    }

    private static func makeConverters(
        from inputFormat: AVAudioFormat,
        format24k: AVAudioFormat,
        format16k: AVAudioFormat
    ) throws -> (AVAudioConverter, AVAudioConverter) {
        guard let converter24k = AVAudioConverter(from: inputFormat, to: format24k),
              let converter16k = AVAudioConverter(from: inputFormat, to: format16k)
        else {
            throw VoiceInputError.audioEngineFailure("无法初始化音频重采样转换器。")
        }
        converter24k.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        converter16k.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        return (converter24k, converter16k)
    }

    private func convertBuffer(
        _ inputBuffer: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        outputFormat: AVAudioFormat
    ) -> Data? {
        for attempt in 0..<2 {
            let ratio = outputFormat.sampleRate / inputBuffer.format.sampleRate
            let capacity = max(64, AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 32)
            guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
                return nil
            }

            var conversionError: NSError?
            let status: AVAudioConverterOutputStatus
            if converterErrorInjector?() == true {
                conversionError = NSError(
                    domain: "com.shawn.voiceinput.audio.converter",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "注入的重采样转换错误"]
                )
                status = .error
            } else {
                let box = SingleUseBufferBox(inputBuffer)
                status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
                    if let nextBuffer = box.buffer {
                        box.buffer = nil
                        outStatus.pointee = .haveData
                        return nextBuffer
                    }
                    outStatus.pointee = .noDataNow
                    return nil
                }
            }

            if conversionError == nil && status != .error {
                return extractPCM16Bytes(from: outputBuffer)
            }

            diagnostics.convertErrorCount += 1
            diagnostics.lastErrorDescription = conversionError?.localizedDescription ?? "AVAudioConverter status=\(status.rawValue)"
            converter.reset()
            if attempt == 1 {
                return nil
            }
        }
        return nil
    }

    private func flushConverter(
        _ converter: AVAudioConverter,
        outputFormat: AVAudioFormat
    ) -> Data? {
        var flushed = Data()
        let frameCapacity: AVAudioFrameCount = 1_024

        for _ in 0..<8 {
            guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: frameCapacity) else {
                break
            }
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            guard conversionError == nil, status != .error else { break }

            if let chunk = extractPCM16Bytes(from: outputBuffer) {
                flushed.append(chunk)
            }
            if status == .endOfStream || outputBuffer.frameLength == 0 {
                break
            }
        }

        return flushed.isEmpty ? nil : flushed
    }

    private func extractPCM16Bytes(from outputBuffer: AVAudioPCMBuffer) -> Data? {
        guard outputBuffer.frameLength > 0 else {
            return nil
        }

        let audioBuffer = outputBuffer.audioBufferList.pointee.mBuffers
        let byteCount = Int(outputBuffer.frameLength) * MemoryLayout<Int16>.size
        guard let mData = audioBuffer.mData, byteCount > 0 else {
            return nil
        }

        return Data(bytes: mData, count: min(byteCount, Int(audioBuffer.mDataByteSize)))
    }
}

private final class SendablePCMBufferBox: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer

    init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }
}

private final class SendableAudioFormatBox: @unchecked Sendable {
    let format: AVAudioFormat

    init(_ format: AVAudioFormat) {
        self.format = format
    }
}

private final class SharedCoreAudioCaptureSession: ActiveCaptureSession, @unchecked Sendable {
    let pathDescription: String

    private let keeper: any LiveInputCaptureSharing
    private let deviceID: AudioDeviceID
    private let asbd: AudioStreamBasicDescription
    private let inputFormat: AVAudioFormat
    private let processor: AudioCaptureProcessor
    private let processingQueue = DispatchQueue(label: "com.shawn.voiceinput.audio.sharedCapture", qos: .userInteractive)
    private let tapLock = OSAllocatedUnfairLock<UUID?>(initialState: nil)

    init(
        keeper: any LiveInputCaptureSharing,
        deviceID: AudioDeviceID,
        asbd: AudioStreamBasicDescription,
        onLevelFrame: @escaping @Sendable (AudioLevelFrame) -> Void,
        onPCMChunk: @escaping @Sendable (AudioPCMChunk) -> Void
    ) throws {
        var mutableASBD = asbd
        guard let inputFormat = AVAudioFormat(streamDescription: &mutableASBD) else {
            throw VoiceInputError.audioEngineFailure("无法构造共享音频输入格式。")
        }

        self.keeper = keeper
        self.deviceID = deviceID
        self.asbd = asbd
        self.inputFormat = inputFormat
        self.processor = try AudioCaptureProcessor(
            inputFormat: inputFormat,
            onLevelFrame: onLevelFrame,
            onPCMChunk: onPCMChunk
        )
        self.pathDescription = "直通预热/\(AudioCaptureProcessor.formatRateTag(inputFormat.sampleRate))"
    }

    func start() throws {
        processor.prepareForStart()

        let streamASBD = asbd
        let captureFormatBox = SendableAudioFormatBox(inputFormat)
        let queue = processingQueue
        let proc = processor

        guard let tapID = keeper.attachCaptureTap(deviceID: deviceID, handler: { inputData in
            guard let pcmBuffer = CoreAudioBufferCopy.makePCMBuffer(
                from: inputData,
                format: captureFormatBox.format,
                asbd: streamASBD
            ) else {
                return
            }
            let box = SendablePCMBufferBox(pcmBuffer)
            queue.async {
                proc.processIncomingBuffer(box.buffer)
            }
        }) else {
            throw VoiceInputError.audioEngineFailure("预热音频链路已释放。")
        }

        tapLock.withLock { $0 = tapID }
        processor.markStarted()
    }

    func stopAndFlush() -> AudioCaptureProcessor.StopResult {
        detachTapIfNeeded()
        processingQueue.sync {}
        return processor.stopAndFlush()
    }

    func stopAndReset(discardBuffers: Bool) {
        detachTapIfNeeded()
        processingQueue.sync {}
        processor.markStopped(discardBuffers: discardBuffers)
    }

    private func detachTapIfNeeded() {
        let tapID = tapLock.withLock { id -> UUID? in
            let current = id
            id = nil
            return current
        }
        if let tapID {
            keeper.detachCaptureTap(id: tapID)
        }
    }
}

private final class AVAudioEngineCaptureSession: ActiveCaptureSession, @unchecked Sendable {
    private static let maxConfigRecoveries = 3

    var pathDescription: String {
        stateLock.withLock { pathDescriptionStorage }
    }

    private let deviceUID: String?
    private let driverFactory: @Sendable () -> any AudioEngineDriving
    private let firstFrameWatchdogDelay: TimeInterval
    private let recoveryQueue = DispatchQueue(label: "com.shawn.voiceinput.audio.engineRecovery", qos: .userInteractive)
    private let stateLock = NSLock()
    private let processor: AudioCaptureProcessor

    private var driver: any AudioEngineDriving
    private var pathDescriptionStorage: String
    private var tapInstalled = false
    private var isEngineStopped = false
    private var isInstallingOrStarting = false
    private var isRecovering = false
    private var configRecoveryCount = 0
    private var didRunWatchdogRecovery = false
    private var configObserver: EngineObserverToken?
    private var watchdogWorkItem: DispatchWorkItem?

    init(
        deviceUID: String?,
        driverFactory: @escaping @Sendable () -> any AudioEngineDriving,
        firstFrameWatchdogDelay: TimeInterval,
        onLevelFrame: @escaping @Sendable (AudioLevelFrame) -> Void,
        onPCMChunk: @escaping @Sendable (AudioPCMChunk) -> Void
    ) throws {
        let initialDriver = driverFactory()
        if let deviceUID, !deviceUID.isEmpty {
            try initialDriver.setInputDevice(uid: deviceUID)
        }

        let detectedFormat = initialDriver.currentInputFormat
        let initialFormat: AVAudioFormat
        if detectedFormat.sampleRate > 0 && detectedFormat.channelCount > 0 {
            initialFormat = detectedFormat
        } else if let fallbackFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1) {
            initialFormat = fallbackFormat
        } else {
            throw VoiceInputError.audioEngineFailure("当前输入设备音频格式无效。")
        }

        self.deviceUID = deviceUID
        self.driverFactory = driverFactory
        self.firstFrameWatchdogDelay = firstFrameWatchdogDelay
        self.driver = initialDriver
        self.processor = try AudioCaptureProcessor(
            inputFormat: initialFormat,
            onLevelFrame: onLevelFrame,
            onPCMChunk: onPCMChunk
        )
        self.pathDescriptionStorage = "AVAudioEngine/\(AudioCaptureProcessor.formatRateTag(initialFormat.sampleRate))"
    }

    func start() throws {
        let currentDriver = stateLock.withLock { () -> any AudioEngineDriving in
            isEngineStopped = false
            return driver
        }

        processor.prepareForStart()

        do {
            try installTapAndStart(on: currentDriver)
            // Stamp start time after engine.start() returns so HAL startup waits do not skew captured duration.
            processor.markStarted()
            scheduleFirstFrameWatchdogIfNeeded()
        } catch {
            stopAndReset(discardBuffers: true)
            throw error
        }
    }

    func stopAndFlush() -> AudioCaptureProcessor.StopResult {
        let wasRunning = removeTapAndResetEngine()
        return processor.stopAndFlush(engineRunningAtStop: wasRunning)
    }

    func stopAndReset(discardBuffers: Bool) {
        _ = removeTapAndResetEngine()
        processor.markStopped(discardBuffers: discardBuffers)
    }

    private func installTapAndStart(on targetDriver: any AudioEngineDriving) throws {
        let preFormat = targetDriver.currentInputFormat
        let approxRate = preFormat.sampleRate > 0 ? preFormat.sampleRate : processor.currentInputFormat.sampleRate
        let tapFrameCount = AVAudioFrameCount(max(512, Int(max(16_000, approxRate) * 0.032)))

        let token = targetDriver.observeConfigurationChange { [weak self] in
            self?.handleConfigurationChange()
        }

        stateLock.withLock {
            isInstallingOrStarting = true
            configObserver?.invalidate()
            configObserver = token
            tapInstalled = true
        }
        defer {
            stateLock.withLock {
                isInstallingOrStarting = false
            }
        }

        let proc = processor
        targetDriver.installInputTap(bufferSize: tapFrameCount) { buffer in
            proc.processIncomingBuffer(buffer)
        }

        try targetDriver.prepareAndStart()

        let activeFormat = targetDriver.currentInputFormat
        guard activeFormat.sampleRate > 0 && activeFormat.channelCount > 0 else {
            throw VoiceInputError.audioEngineFailure("当前输入设备音频格式无效。")
        }

        _ = processor.rebuildConvertersIfNeeded(for: activeFormat)
        stateLock.withLock {
            pathDescriptionStorage = "AVAudioEngine/\(AudioCaptureProcessor.formatRateTag(activeFormat.sampleRate))"
        }
    }

    private func scheduleFirstFrameWatchdogIfNeeded() {
        guard firstFrameWatchdogDelay > 0 else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.performWatchdogRecovery()
        }
        let scheduled = stateLock.withLock { () -> Bool in
            guard !isEngineStopped else { return false }
            watchdogWorkItem?.cancel()
            watchdogWorkItem = work
            return true
        }
        if scheduled {
            recoveryQueue.asyncAfter(deadline: .now() + firstFrameWatchdogDelay, execute: work)
        }
    }

    private func handleConfigurationChange() {
        recoveryQueue.async { [weak self] in
            self?.performConfigurationChangeRecovery()
        }
    }

    private func performConfigurationChangeRecovery() {
        let context: (driver: any AudioEngineDriving, hadTap: Bool)? = stateLock.withLock {
            guard !isEngineStopped,
                  !isInstallingOrStarting,
                  !isRecovering,
                  configRecoveryCount < Self.maxConfigRecoveries
            else {
                return nil
            }
            isRecovering = true
            configRecoveryCount += 1
            let currentTap = tapInstalled
            tapInstalled = false
            configObserver?.invalidate()
            configObserver = nil
            return (driver, currentTap)
        }
        guard let context else { return }
        defer {
            stateLock.withLock { isRecovering = false }
        }

        processor.recordConfigChange()
        AirbandEventLog.shared.log("AVAudioEngine configuration changed; rebuilding input tap and converters")

        if context.hadTap {
            context.driver.removeInputTap()
        }
        context.driver.stopAndReset()

        let stoppedNow = stateLock.withLock { isEngineStopped }
        guard !stoppedNow else { return }

        do {
            if let deviceUID, !deviceUID.isEmpty {
                try context.driver.setInputDevice(uid: deviceUID)
            }
            try installTapAndStart(on: context.driver)
        } catch {
            AirbandEventLog.shared.log("AVAudioEngine config change recovery failed: \(error.localizedDescription)")
        }
    }

    private func performWatchdogRecovery() {
        let oldContext: (driver: any AudioEngineDriving, hadTap: Bool)? = stateLock.withLock {
            watchdogWorkItem = nil
            guard !isEngineStopped, !isRecovering, !didRunWatchdogRecovery else {
                return nil
            }
            let hasFrames = processor.callbackCount > 0 && processor.inputFrameCount > 0
            if hasFrames && driver.isRunning {
                return nil
            }
            didRunWatchdogRecovery = true
            isRecovering = true
            let currentTap = tapInstalled
            tapInstalled = false
            configObserver?.invalidate()
            configObserver = nil
            return (driver, currentTap)
        }
        guard let oldContext else { return }
        defer {
            stateLock.withLock { isRecovering = false }
        }

        processor.recordWatchdogRecovery()
        AirbandEventLog.shared.log(
            "AVAudioEngine first-frame watchdog triggered (callbacks=\(processor.callbackCount), frames=\(processor.inputFrameCount), running=\(oldContext.driver.isRunning)); rebuilding session"
        )

        if oldContext.hadTap {
            oldContext.driver.removeInputTap()
        }
        oldContext.driver.stopAndReset()

        let stoppedNow = stateLock.withLock { isEngineStopped }
        guard !stoppedNow else { return }

        do {
            let replacement = driverFactory()
            if let deviceUID, !deviceUID.isEmpty {
                try replacement.setInputDevice(uid: deviceUID)
            }
            stateLock.withLock {
                driver = replacement
            }
            try installTapAndStart(on: replacement)
        } catch {
            AirbandEventLog.shared.log("AVAudioEngine watchdog rebuild failed: \(error.localizedDescription)")
        }
    }

    @discardableResult
    private func removeTapAndResetEngine() -> Bool {
        let shouldTeardown = stateLock.withLock { () -> Bool in
            guard !isEngineStopped else { return false }
            isEngineStopped = true
            watchdogWorkItem?.cancel()
            watchdogWorkItem = nil
            configObserver?.invalidate()
            configObserver = nil
            return true
        }
        guard shouldTeardown else { return false }

        // Drain any in-flight config/watchdog recovery before inspecting running state and resetting.
        recoveryQueue.sync {}

        let (currentDriver, hadTap) = stateLock.withLock { () -> (any AudioEngineDriving, Bool) in
            let tap = tapInstalled
            tapInstalled = false
            return (driver, tap)
        }

        let wasRunning = currentDriver.isRunning
        if hadTap {
            currentDriver.removeInputTap()
        }
        currentDriver.stopAndReset()
        return wasRunning
    }
}

private extension AudioRecordingService {
    static let maxPCM16kBytesStorage = maxPCM16kBytes
    static let chunkBytes24kStorage = chunkBytes24k
    static let levelEmitIntervalStorage = levelEmitInterval

    static func deviceIDLookup(uid: String) -> AudioDeviceID? {
        audioDeviceID(forUID: uid)
    }
}

// MARK: - 9-Band Spectrum & RMS Meter

private final class SpectrumAnalyzer {
    private static let bandCount = 9
    private static let fftSize = 512
    private static let log2N = vDSP_Length(9)

    private let sampleRate: Double
    private let fftSetup: FFTSetup?
    private let window: [Float]
    private var smoothedBands: [Float]
    private var smoothedRMS: Float = 0

    // Log-spaced speech center boundaries across 80 Hz ... 7200 Hz
    private let bandEdgesHz: [(low: Double, high: Double)] = [
        (80, 150),
        (150, 260),
        (260, 440),
        (440, 720),
        (720, 1_150),
        (1_150, 1_850),
        (1_850, 3_000),
        (3_000, 4_800),
        (4_800, 7_500)
    ]

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        self.fftSetup = vDSP_create_fftsetup(Self.log2N, FFTRadix(kFFTRadix2))
        var hann = [Float](repeating: 0, count: Self.fftSize)
        vDSP_hann_window(&hann, vDSP_Length(Self.fftSize), Int32(vDSP_HANN_NORM))
        self.window = hann
        self.smoothedBands = [Float](repeating: 0, count: Self.bandCount)
    }

    deinit {
        if let fftSetup {
            vDSP_destroy_fftsetup(fftSetup)
        }
    }

    func analyze(buffer: AVAudioPCMBuffer, duration: TimeInterval) -> AudioLevelFrame {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else {
            return AudioLevelFrame(rms: 0, bands: smoothedBands, duration: duration)
        }

        let monoSamples = extractMonoFloatSamples(from: buffer, maxCount: Self.fftSize)
        var rmsValue: Float = 0
        if !monoSamples.isEmpty {
            vDSP_rmsqv(monoSamples, 1, &rmsValue, vDSP_Length(monoSamples.count))
        }

        let normalizedRMS = normalizeAmplitudeToUnit(rmsValue, floorDB: -56, ceilingDB: -10)
        smoothedRMS = smooth(previous: smoothedRMS, target: normalizedRMS)

        let rawBands = computeSpectrumBands(samples: monoSamples)
        for idx in 0..<Self.bandCount {
            let candidate = max(rawBands[idx], normalizedRMS * 0.45)
            smoothedBands[idx] = smooth(previous: smoothedBands[idx], target: candidate)
        }

        return AudioLevelFrame(
            rms: smoothedRMS,
            bands: smoothedBands,
            duration: duration
        )
    }

    private func extractMonoFloatSamples(from buffer: AVAudioPCMBuffer, maxCount: Int) -> [Float] {
        let count = min(Int(buffer.frameLength), maxCount)
        guard count > 0 else { return [] }

        if let floatData = buffer.floatChannelData {
            let ptr = floatData[0]
            let start = Int(buffer.frameLength) - count
            return Array(UnsafeBufferPointer(start: ptr.advanced(by: max(0, start)), count: count))
        }

        if let int16Data = buffer.int16ChannelData {
            let ptr = int16Data[0]
            let start = Int(buffer.frameLength) - count
            let slice = UnsafeBufferPointer(start: ptr.advanced(by: max(0, start)), count: count)
            let scale: Float = 1.0 / Float(Int16.max)
            return slice.map { Float($0) * scale }
        }

        return []
    }

    private func computeSpectrumBands(samples: [Float]) -> [Float] {
        guard let fftSetup, !samples.isEmpty else {
            return [Float](repeating: 0, count: Self.bandCount)
        }

        var padded = [Float](repeating: 0, count: Self.fftSize)
        let copyCount = min(samples.count, Self.fftSize)
        padded.replaceSubrange(0..<copyCount, with: samples.prefix(copyCount))
        vDSP_vmul(padded, 1, window, 1, &padded, 1, vDSP_Length(Self.fftSize))

        let halfSize = Self.fftSize / 2
        var real = [Float](repeating: 0, count: halfSize)
        var imag = [Float](repeating: 0, count: halfSize)
        var magnitudes = [Float](repeating: 0, count: halfSize)

        real.withUnsafeMutableBufferPointer { realPtr in
            imag.withUnsafeMutableBufferPointer { imagPtr in
                var split = DSPSplitComplex(realp: realPtr.baseAddress!, imagp: imagPtr.baseAddress!)
                padded.withUnsafeBufferPointer { paddedPtr in
                    paddedPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { complexPtr in
                        vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(halfSize))
                    }
                }
                vDSP_fft_zrip(fftSetup, &split, 1, Self.log2N, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(halfSize))
            }
        }

        let hzPerBin = sampleRate / Double(Self.fftSize)
        let normScale = 1.0 / Float(Self.fftSize * Self.fftSize)
        var bands = [Float](repeating: 0, count: Self.bandCount)

        for (index, edge) in bandEdgesHz.enumerated() {
            let lowBin = max(1, Int(floor(edge.low / hzPerBin)))
            let highBin = min(halfSize - 1, max(lowBin, Int(ceil(edge.high / hzPerBin))))
            var maxEnergy: Float = 0
            for bin in lowBin...highBin {
                maxEnergy = max(maxEnergy, magnitudes[bin] * normScale)
            }
            let amplitude = sqrt(max(0, maxEnergy)) * 4.0
            bands[index] = normalizeAmplitudeToUnit(amplitude, floorDB: -54, ceilingDB: -8)
        }

        return bands
    }

    private func normalizeAmplitudeToUnit(_ amplitude: Float, floorDB: Float, ceilingDB: Float) -> Float {
        guard amplitude > 1e-7 else { return 0 }
        let db = 20.0 * log10(amplitude)
        let normalized = (db - floorDB) / (ceilingDB - floorDB)
        return min(1.0, max(0.0, normalized))
    }

    private func smooth(previous: Float, target: Float) -> Float {
        let alpha: Float = target >= previous ? 0.45 : 0.22
        return previous + alpha * (target - previous)
    }
}
