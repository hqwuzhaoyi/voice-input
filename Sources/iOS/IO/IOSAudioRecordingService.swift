import Accelerate
@preconcurrency import AVFoundation
import Foundation
import OSLog

/// iOS microphone capture service built on `AVAudioSession` + `AVAudioEngine`.
/// Emits ~30 Hz normalized 9-bar level frames and 24 kHz mono PCM16 chunks, returning a 16 kHz WAV on stop.
final class IOSAudioRecordingService: AudioRecordingServicing, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.shawn.voiceinput.ios", category: "audio")
    private static let maxPCM16kBytes = 24 * 1024 * 1024
    private static let chunkBytes24k = 4_800 // ~100 ms at 24 kHz mono Int16 (48,000 B/s)
    private static let levelEmitInterval: TimeInterval = 1.0 / 30.0
    private static let minimumRecordingDuration: TimeInterval = 0.25

    private let lock = NSLock()
    private var levelContinuations: [UUID: AsyncStream<AudioLevelFrame>.Continuation] = [:]
    private var chunkContinuations: [UUID: AsyncStream<AudioPCMChunk>.Continuation] = [:]
    private var warmSession: IOSCaptureSession?
    private var warmStandbyEnabled = false
    private var isCapturing = false
    private var _onBackgroundSessionInvalidated: (@Sendable () -> Void)?
    nonisolated(unsafe) private var interruptionObserver: NSObjectProtocol?
    nonisolated(unsafe) private var routeChangeObserver: NSObjectProtocol?
    nonisolated(unsafe) private var mediaResetObserver: NSObjectProtocol?

    var onBackgroundSessionInvalidated: (@Sendable () -> Void)? {
        get { lock.withLock { _onBackgroundSessionInvalidated } }
        set { lock.withLock { _onBackgroundSessionInvalidated = newValue } }
    }

    var isBackgroundSessionRunning: Bool {
        let (session, standby) = lock.withLock { (warmSession, warmStandbyEnabled) }
        guard standby, let session else { return false }
        return session.isEngineRunning
    }

    init() {
        let session = AVAudioSession.sharedInstance()
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: nil
        ) { [weak self] notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            self?.handleAudioSessionInterruption(rawType: rawType, rawOptions: rawOptions)
        }
        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: nil
        ) { [weak self] _ in
            self?.handleMediaServicesReset()
        }
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: nil
        ) { [weak self] notification in
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            self?.handleAudioSessionRouteChange(rawReason: rawReason)
        }
    }

    deinit {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
        if let mediaResetObserver {
            NotificationCenter.default.removeObserver(mediaResetObserver)
        }

        let session: IOSCaptureSession?
        let levelValues: [AsyncStream<AudioLevelFrame>.Continuation]
        let chunkValues: [AsyncStream<AudioPCMChunk>.Continuation]

        lock.lock()
        session = warmSession
        warmSession = nil
        warmStandbyEnabled = false
        isCapturing = false
        _onBackgroundSessionInvalidated = nil
        levelValues = Array(levelContinuations.values)
        chunkValues = Array(chunkContinuations.values)
        levelContinuations.removeAll()
        chunkContinuations.removeAll()
        lock.unlock()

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
        let session = AVAudioSession.sharedInstance()
        let inputs = session.availableInputs ?? []
        let activeUID = session.currentRoute.inputs.first?.uid
        return inputs.map { port in
            AudioDeviceInfo(
                uid: port.uid,
                name: port.portName,
                isDefault: port.uid == activeUID
            )
        }
    }

    /// Requests microphone permission on iOS using `AVAudioApplication`.
    static func requestMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }

    static var isMicrophoneAuthorized: Bool {
        AVAudioApplication.shared.recordPermission == .granted
    }

    /// Starts a warm standby `AVAudioEngine` input session so the iOS host app stays awake
    /// in the background and can start capturing immediately when triggered by `VoiceInputKeyboard`.
    func prepareBackgroundSession() async throws {
        guard await Self.requestMicrophonePermission() else {
            throw VoiceInputError.microphonePermissionDenied
        }
        try Self.configureAudioSession()

        let audioSession = AVAudioSession.sharedInstance()
        let currentRouteInputUID = audioSession.currentRoute.inputs.first?.uid
        let currentSessionRate = audioSession.sampleRate

        let existing = lock.withLock { () -> IOSCaptureSession? in
            warmStandbyEnabled = true
            return warmSession
        }

        if let existing, existing.matchesCurrentRoute(inputUID: currentRouteInputUID, sessionSampleRate: currentSessionRate) {
            if existing.isEngineRunning {
                Self.logger.notice("prepareBackgroundSession reused already-running warm standby engine")
                return
            }
            do {
                try existing.restartEngine()
                Self.logger.notice("prepareBackgroundSession restarted stopped warm standby engine")
                return
            } catch {
                Self.logger.error("prepareBackgroundSession failed to restart warm engine: \(error.localizedDescription)")
                let removed = lock.withLock { () -> Bool in
                    if warmSession === existing {
                        warmSession = nil
                        return true
                    }
                    return false
                }
                if removed {
                    existing.stopAndReset(discardBuffers: true)
                }
            }
        } else if let existing {
            Self.logger.notice("prepareBackgroundSession discarding warm engine due to route drift uid=\(currentRouteInputUID ?? "nil") sr=\(currentSessionRate)")
            let removed = lock.withLock { () -> Bool in
                if warmSession === existing {
                    warmSession = nil
                    return true
                }
                return false
            }
            if removed {
                existing.stopAndReset(discardBuffers: true)
            }
        }

        let session = try makeCaptureSession()
        let previous = lock.withLock { () -> IOSCaptureSession? in
            let old = warmSession
            warmSession = session
            return old
        }
        previous?.stopAndReset(discardBuffers: true)

        do {
            try session.start()
            Self.logger.notice("prepareBackgroundSession started fresh warm standby engine")
        } catch {
            Self.logger.error("prepareBackgroundSession failed to start engine: \(error.localizedDescription)")
            lock.withLock {
                if warmSession === session {
                    warmSession = nil
                    warmStandbyEnabled = false
                }
            }
            session.stopAndReset(discardBuffers: true)
            throw error
        }
    }

    func endBackgroundSession() async {
        let (sessionToStop, shouldDeactivate) = lock.withLock { () -> (IOSCaptureSession?, Bool) in
            warmStandbyEnabled = false
            guard !isCapturing else {
                return (nil, false)
            }
            let session = warmSession
            warmSession = nil
            return (session, true)
        }

        Self.logger.notice("endBackgroundSession stoppingWarm=\(sessionToStop != nil) deactivateAudioSession=\(shouldDeactivate)")
        sessionToStop?.stopAndReset(discardBuffers: true)
        if shouldDeactivate {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    func startRecording(deviceUID: String?) async throws {
        guard await Self.requestMicrophonePermission() else {
            throw VoiceInputError.microphonePermissionDenied
        }

        let audioSession = AVAudioSession.sharedInstance()
        let currentRouteInputUID = audioSession.currentRoute.inputs.first?.uid
        let currentSessionRate = audioSession.sampleRate
        let requestedPreferredSwitch = deviceUID.map { !$0.isEmpty && $0 != currentRouteInputUID } ?? false

        if !requestedPreferredSwitch,
           let existingWarm = lock.withLock({ warmSession }),
           existingWarm.matchesCurrentRoute(inputUID: currentRouteInputUID, sessionSampleRate: currentSessionRate) {
            if existingWarm.isEngineRunning {
                Self.logger.notice("startRecording reusing running warm standby engine")
                lock.withLock {
                    isCapturing = true
                }
                existingWarm.beginCapture()
                return
            }

            do {
                Self.logger.notice("startRecording reactivating warm standby session without setCategory")
                try audioSession.setActive(true)
                try existingWarm.restartEngine()
                lock.withLock {
                    isCapturing = true
                }
                existingWarm.beginCapture()
                return
            } catch {
                Self.logger.error("startRecording failed to reuse warm standby engine: \(error.localizedDescription)")
                let removed = lock.withLock { () -> Bool in
                    isCapturing = false
                    if warmSession === existingWarm {
                        warmSession = nil
                        return true
                    }
                    return false
                }
                if removed {
                    existingWarm.stopAndReset(discardBuffers: true)
                }
            }
        } else if !requestedPreferredSwitch, lock.withLock({ warmSession != nil }) {
            Self.logger.notice("startRecording bypassing warm session due to route drift uid=\(currentRouteInputUID ?? "nil") sr=\(currentSessionRate)")
        }

        Self.logger.notice("startRecording creating cold capture session switchPreferred=\(requestedPreferredSwitch)")
        try Self.configureAudioSession(preferredInputUID: deviceUID)

        let previousSession = takeWarmSession()
        previousSession?.stopAndReset(discardBuffers: true)

        let session = try makeCaptureSession()
        lock.withLock {
            warmSession = session
            isCapturing = true
        }
        session.beginCapture()

        do {
            try session.start()
        } catch {
            lock.withLock {
                isCapturing = false
                if warmSession === session {
                    warmSession = nil
                    warmStandbyEnabled = false
                }
            }
            session.stopAndReset(discardBuffers: true)
            throw error
        }
    }

    func stopRecording() async throws -> RecordingResult {
        enum StopDisposition {
            case keepWarm(IOSCaptureSession)
            case teardown(IOSCaptureSession)
        }

        let disposition: StopDisposition? = lock.withLock {
            guard isCapturing, let session = warmSession else {
                return nil
            }
            isCapturing = false
            if warmStandbyEnabled {
                return .keepWarm(session)
            } else {
                warmSession = nil
                return .teardown(session)
            }
        }

        guard let disposition else {
            throw VoiceInputError.emptyAudioData
        }

        let captured: IOSCaptureSession.StopResult
        let stoppedSession: IOSCaptureSession
        switch disposition {
        case .keepWarm(let session):
            stoppedSession = session
            captured = session.endCaptureAndFlush()
            Self.logger.notice("stopRecording flushed while keeping warm standby engine elapsed=\(captured.elapsedDuration)")
        case .teardown(let session):
            stoppedSession = session
            captured = session.stopAndFlush()
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            Self.logger.notice("stopRecording tore down engine elapsed=\(captured.elapsedDuration)")
        }

        guard captured.elapsedDuration >= Self.minimumRecordingDuration else {
            throw VoiceInputError.recordingTooShort
        }
        guard !captured.pcm16kData.isEmpty else {
            throw VoiceInputError.emptyAudioData
        }
        guard captured.hasAudibleSignal else {
            Self.logger.error("stopRecording rejected silent/all-zero capture maxAbs=\(captured.maxPCM16kAbsSample); invalidating warm session")
            invalidateWarmSessionAfterSilentFailure(stoppedSession)
            throw VoiceInputError.emptyAudioData
        }

        if let remaining24k = captured.remaining24kChunk {
            broadcastPCMChunk(remaining24k)
        }

        let wavData = WAVEncoder.encodePCM16(
            pcmData: captured.pcm16kData,
            sampleRate: 16_000,
            channels: 1
        )
        let duration = Double(captured.pcm16kData.count) / Double(16_000 * MemoryLayout<Int16>.size)
        return RecordingResult(
            wavData: wavData,
            duration: duration,
            sampleRate: 16_000,
            byteCount: wavData.count
        )
    }

    func cancelRecording() async {
        enum CancelDisposition {
            case keepWarm(IOSCaptureSession)
            case teardown(IOSCaptureSession)
        }

        let disposition: CancelDisposition? = lock.withLock {
            guard let session = warmSession else {
                isCapturing = false
                return nil
            }
            isCapturing = false
            if warmStandbyEnabled {
                return .keepWarm(session)
            } else {
                warmSession = nil
                return .teardown(session)
            }
        }

        switch disposition {
        case .keepWarm(let session):
            session.cancelCapture()
            Self.logger.notice("cancelRecording kept warm standby engine running")
        case .teardown(let session):
            session.stopAndReset(discardBuffers: true)
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            Self.logger.notice("cancelRecording tore down engine")
        case nil:
            break
        }
    }

    // MARK: - Helpers

    private func makeCaptureSession() throws -> IOSCaptureSession {
        try IOSCaptureSession(
            onLevelFrame: { [weak self] frame in
                self?.broadcastLevelFrame(frame)
            },
            onPCMChunk: { [weak self] chunk in
                self?.broadcastPCMChunk(chunk)
            },
            onConfigurationChange: { [weak self] in
                Task { [weak self] in
                    self?.handleRouteOrConfigurationChange(source: "engineConfigChange")
                }
            },
            onSustainedZeroInput: { [weak self] in
                Task { [weak self] in
                    self?.handleSustainedZeroInput()
                }
            }
        )
    }

    private func handleAudioSessionRouteChange(rawReason: UInt?) {
        guard let rawReason, let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else {
            return
        }
        switch reason {
        case .newDeviceAvailable,
             .oldDeviceUnavailable,
             .categoryChange,
             .override,
             .wakeFromSleep,
             .routeConfigurationChange:
            Task { [weak self] in
                self?.handleRouteOrConfigurationChange(source: "routeChange(\(reason.rawValue))")
            }
        default:
            break
        }
    }

    private func handleRouteOrConfigurationChange(source: String) {
        let (session, standby, capturing) = lock.withLock { (warmSession, warmStandbyEnabled, isCapturing) }
        guard let session else { return }

        let audioSession = AVAudioSession.sharedInstance()
        let currentUID = audioSession.currentRoute.inputs.first?.uid
        let currentRate = audioSession.sampleRate
        if session.isEngineRunning && session.matchesCurrentRoute(inputUID: currentUID, sessionSampleRate: currentRate) {
            return
        }

        Self.logger.notice(
            "Reconfiguring capture session source=\(source) capturing=\(capturing) standby=\(standby) newUID=\(currentUID ?? "nil") newRate=\(currentRate)"
        )
        do {
            try audioSession.setActive(true)
            try session.reconfigureForCurrentHardwareFormat()
            return
        } catch {
            Self.logger.error("Capture session reconfigure failed source=\(source): \(error.localizedDescription)")
        }

        guard !capturing else { return }
        let removed = lock.withLock { () -> Bool in
            if warmSession === session && !isCapturing {
                warmSession = nil
                return true
            }
            return false
        }
        if removed {
            session.stopAndReset(discardBuffers: true)
        }

        guard standby else { return }
        do {
            try Self.configureAudioSession()
            let replacement = try makeCaptureSession()
            let previous = lock.withLock { () -> IOSCaptureSession? in
                guard warmStandbyEnabled, !isCapturing else { return nil }
                let old = warmSession
                warmSession = replacement
                return old
            }
            previous?.stopAndReset(discardBuffers: true)
            if lock.withLock({ warmSession === replacement }) {
                try replacement.start()
                Self.logger.notice("Recreated warm standby session after route change source=\(source)")
            } else {
                replacement.stopAndReset(discardBuffers: true)
            }
        } catch {
            Self.logger.error("Failed to recreate warm standby session after route change: \(error.localizedDescription)")
            let handler = lock.withLock { () -> (@Sendable () -> Void)? in
                warmStandbyEnabled = false
                warmSession = nil
                return _onBackgroundSessionInvalidated
            }
            handler?()
        }
    }

    private func handleSustainedZeroInput() {
        let (session, capturing) = lock.withLock { (warmSession, isCapturing) }
        guard capturing, let session else { return }

        Self.logger.warning("Sustained zero-amplitude input detected during capture; bouncing audio session and engine tap")
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            try session.reconfigureForCurrentHardwareFormat()
            Self.logger.notice("Bounced audio session and tap after sustained zero input")
        } catch {
            Self.logger.error("Failed silent-input recovery reconfigure: \(error.localizedDescription)")
        }
    }

    private func invalidateWarmSessionAfterSilentFailure(_ session: IOSCaptureSession) {
        let removed = lock.withLock { () -> IOSCaptureSession? in
            guard warmSession === session, !isCapturing else { return nil }
            warmSession = nil
            return session
        }
        removed?.stopAndReset(discardBuffers: true)
    }

    private func handleAudioSessionInterruption(rawType: UInt?, rawOptions: UInt?) {
        guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            return
        }

        switch type {
        case .began:
            Self.logger.warning("AVAudioSession interruption began")
        case .ended:
            let options = rawOptions.map { AVAudioSession.InterruptionOptions(rawValue: $0) } ?? []
            let (session, standby) = lock.withLock { (warmSession, warmStandbyEnabled) }
            Self.logger.notice("AVAudioSession interruption ended shouldResume=\(options.contains(.shouldResume)) standby=\(standby)")
            guard standby else { return }

            if options.contains(.shouldResume), let session {
                do {
                    try AVAudioSession.sharedInstance().setActive(true)
                    try session.restartEngine()
                    Self.logger.notice("Resumed warm standby engine after interruption")
                    return
                } catch {
                    Self.logger.error("Failed to resume warm standby engine after interruption: \(error.localizedDescription)")
                }
            }

            let sessionToStop: IOSCaptureSession? = lock.withLock {
                warmStandbyEnabled = false
                isCapturing = false
                let current = warmSession
                warmSession = nil
                return current
            }
            let handler = lock.withLock { _onBackgroundSessionInvalidated }
            sessionToStop?.stopAndReset(discardBuffers: true)
            handler?()
        @unknown default:
            break
        }
    }

    private func handleMediaServicesReset() {
        let (sessionToStop, handler, hadWarm) = lock.withLock { () -> (IOSCaptureSession?, (@Sendable () -> Void)?, Bool) in
            let hadStandbyOrSession = warmStandbyEnabled || warmSession != nil
            warmStandbyEnabled = false
            isCapturing = false
            let current = warmSession
            warmSession = nil
            return (current, _onBackgroundSessionInvalidated, hadStandbyOrSession)
        }
        Self.logger.error("AVAudioSession mediaServicesWereReset hadWarm=\(hadWarm)")
        sessionToStop?.stopAndReset(discardBuffers: true)
        if hadWarm {
            handler?()
        }
    }

    private static func configureAudioSession(preferredInputUID: String? = nil) throws {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]
            )
            if let preferredInputUID,
               !preferredInputUID.isEmpty,
               let port = audioSession.availableInputs?.first(where: { $0.uid == preferredInputUID }) {
                try? audioSession.setPreferredInput(port)
            }
            try audioSession.setActive(true)
        } catch {
            throw VoiceInputError.audioEngineFailure("音频会话配置失败：\(error.localizedDescription)")
        }
    }

    private func takeWarmSession() -> IOSCaptureSession? {
        lock.lock()
        let session = warmSession
        warmSession = nil
        lock.unlock()
        return session
    }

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
        let targets = Array(levelContinuations.values)
        lock.unlock()
        for continuation in targets {
            continuation.yield(frame)
        }
    }

    private func broadcastPCMChunk(_ chunk: AudioPCMChunk) {
        lock.lock()
        let targets = Array(chunkContinuations.values)
        lock.unlock()
        for continuation in targets {
            continuation.yield(chunk)
        }
    }

    fileprivate static var maxPCM16kBytesLimit: Int { maxPCM16kBytes }
    fileprivate static var chunkBytes24kLimit: Int { chunkBytes24k }
    fileprivate static var levelInterval: TimeInterval { levelEmitInterval }
}

// MARK: - IOSCaptureSession

private final class IOSCaptureSession: @unchecked Sendable {
    struct StopResult {
        var pcm16kData: Data
        var remaining24kChunk: AudioPCMChunk?
        var elapsedDuration: TimeInterval
        var hasAudibleSignal: Bool
        var maxPCM16kAbsSample: Int
    }

    private let stateLock = NSLock()
    private let engine: AVAudioEngine
    private let pipeline: IOSAudioCapturePipeline
    private var tapFormat: AVAudioFormat
    private var routeInputUID: String?

    private let onLevelFrame: @Sendable (AudioLevelFrame) -> Void
    private let onPCMChunk: @Sendable (AudioPCMChunk) -> Void
    private let onConfigurationChange: @Sendable () -> Void
    private let onSustainedZeroInput: @Sendable () -> Void
    nonisolated(unsafe) private var configChangeObserver: NSObjectProtocol?

    private var isStopped = false
    private var isCapturing = false
    private var tapInstalled = false
    private var startedUptime: TimeInterval = 0
    private var lastLevelEmittedUptime: TimeInterval = 0

    var isEngineRunning: Bool {
        engine.isRunning
    }

    init(
        onLevelFrame: @escaping @Sendable (AudioLevelFrame) -> Void,
        onPCMChunk: @escaping @Sendable (AudioPCMChunk) -> Void,
        onConfigurationChange: @escaping @Sendable () -> Void,
        onSustainedZeroInput: @escaping @Sendable () -> Void
    ) throws {
        let engine = AVAudioEngine()
        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        let pipeline = try IOSAudioCapturePipeline(inputFormat: inputFormat)

        self.engine = engine
        self.pipeline = pipeline
        self.tapFormat = inputFormat
        self.routeInputUID = AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid
        self.onLevelFrame = onLevelFrame
        self.onPCMChunk = onPCMChunk
        self.onConfigurationChange = onConfigurationChange
        self.onSustainedZeroInput = onSustainedZeroInput

        self.configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.handleEngineConfigurationChange()
        }
    }

    deinit {
        if let configChangeObserver {
            NotificationCenter.default.removeObserver(configChangeObserver)
        }
    }

    func matchesCurrentRoute(inputUID: String?, sessionSampleRate: Double) -> Bool {
        stateLock.withLock {
            guard !isStopped else { return false }
            guard routeInputUID == inputUID else { return false }
            if sessionSampleRate > 0 {
                return pipeline.inputSignature.matches(sampleRate: sessionSampleRate)
            }
            return true
        }
    }

    func start() throws {
        let format = stateLock.withLock { () -> AVAudioFormat in
            isStopped = false
            tapInstalled = true
            return tapFormat
        }
        let tapFrames = AVAudioFrameCount(max(512, Int(format.sampleRate * 0.032)))

        engine.inputNode.installTap(onBus: 0, bufferSize: tapFrames, format: format) { [weak self] buffer, _ in
            self?.processIncomingBuffer(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            stopAndReset(discardBuffers: true)
            throw VoiceInputError.audioEngineFailure(error.localizedDescription)
        }
    }

    func restartEngine() throws {
        stateLock.lock()
        let stopped = isStopped
        stateLock.unlock()
        guard !stopped else {
            throw VoiceInputError.audioEngineFailure("音频捕获会话已停止。")
        }
        if !engine.isRunning {
            engine.prepare()
            do {
                try engine.start()
            } catch {
                throw VoiceInputError.audioEngineFailure(error.localizedDescription)
            }
        }
    }

    func reconfigureForCurrentHardwareFormat() throws {
        let hadTap: Bool = try stateLock.withLock {
            guard !isStopped else {
                throw VoiceInputError.audioEngineFailure("音频捕获会话已停止。")
            }
            let currentHadTap = tapInstalled
            tapInstalled = false
            return currentHadTap
        }

        if hadTap {
            engine.inputNode.removeTap(onBus: 0)
        }
        engine.stop()

        let newFormat = engine.inputNode.outputFormat(forBus: 0)
        guard newFormat.sampleRate > 0, newFormat.channelCount > 0 else {
            throw VoiceInputError.audioEngineFailure("当前麦克风输入格式无效。")
        }
        let newRouteUID = AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid

        try stateLock.withLock {
            guard !isStopped else {
                throw VoiceInputError.audioEngineFailure("音频捕获会话已停止。")
            }
            try pipeline.rebuildConvertersIfNeeded(for: newFormat)
            tapFormat = newFormat
            routeInputUID = newRouteUID
            tapInstalled = true
        }

        let tapFrames = AVAudioFrameCount(max(512, Int(newFormat.sampleRate * 0.032)))
        engine.inputNode.installTap(onBus: 0, bufferSize: tapFrames, format: newFormat) { [weak self] buffer, _ in
            self?.processIncomingBuffer(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw VoiceInputError.audioEngineFailure(error.localizedDescription)
        }
    }

    func beginCapture() {
        stateLock.lock()
        startedUptime = ProcessInfo.processInfo.systemUptime
        lastLevelEmittedUptime = 0
        pipeline.resetForNewCapture()
        isCapturing = true
        stateLock.unlock()
    }

    func endCaptureAndFlush() -> StopResult {
        stateLock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = startedUptime > 0 ? max(0, now - startedUptime) : 0
        isCapturing = false
        startedUptime = 0
        lastLevelEmittedUptime = 0
        let flushed = pipeline.flushAndReset()
        stateLock.unlock()

        return StopResult(
            pcm16kData: flushed.pcm16kData,
            remaining24kChunk: flushed.remaining24kChunk,
            elapsedDuration: elapsed,
            hasAudibleSignal: flushed.hasAudibleSignal,
            maxPCM16kAbsSample: flushed.maxPCM16kAbsSample
        )
    }

    func cancelCapture() {
        stateLock.lock()
        isCapturing = false
        startedUptime = 0
        lastLevelEmittedUptime = 0
        pipeline.resetForNewCapture()
        stateLock.unlock()
    }

    func stopAndFlush() -> StopResult {
        removeTapAndResetEngine()

        stateLock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = startedUptime > 0 ? max(0, now - startedUptime) : 0
        isCapturing = false
        startedUptime = 0
        lastLevelEmittedUptime = 0
        let flushed = pipeline.flushAndReset()
        stateLock.unlock()

        return StopResult(
            pcm16kData: flushed.pcm16kData,
            remaining24kChunk: flushed.remaining24kChunk,
            elapsedDuration: elapsed,
            hasAudibleSignal: flushed.hasAudibleSignal,
            maxPCM16kAbsSample: flushed.maxPCM16kAbsSample
        )
    }

    func stopAndReset(discardBuffers: Bool) {
        removeTapAndResetEngine()
        if discardBuffers {
            stateLock.lock()
            isCapturing = false
            startedUptime = 0
            lastLevelEmittedUptime = 0
            pipeline.resetForNewCapture()
            stateLock.unlock()
        }
    }

    private func handleEngineConfigurationChange() {
        let shouldNotify = stateLock.withLock { !isStopped }
        if shouldNotify {
            onConfigurationChange()
        }
    }

    private func removeTapAndResetEngine() {
        let shouldTeardown: Bool
        stateLock.lock()
        shouldTeardown = !isStopped
        isStopped = true
        isCapturing = false
        let hadTap = tapInstalled
        tapInstalled = false
        stateLock.unlock()

        guard shouldTeardown else { return }
        if hadTap {
            engine.inputNode.removeTap(onBus: 0)
        }
        engine.stop()
        engine.reset()
    }

    private func processIncomingBuffer(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }

        stateLock.lock()
        guard !isStopped, isCapturing else {
            stateLock.unlock()
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let shouldEmitLevel = lastLevelEmittedUptime == 0
            || (now - lastLevelEmittedUptime) >= IOSAudioRecordingService.levelInterval
        if shouldEmitLevel {
            lastLevelEmittedUptime = now
        }
        let elapsed = startedUptime > 0 ? max(0, now - startedUptime) : 0
        let output = pipeline.processBuffer(buffer, elapsed: elapsed, shouldEmitLevel: shouldEmitLevel)
        stateLock.unlock()

        for chunk in output.chunks24k {
            onPCMChunk(chunk)
        }
        if let frame = output.levelFrame {
            onLevelFrame(frame)
        }
        if output.shouldAttemptSilentRecovery {
            onSustainedZeroInput()
        }
    }
}

// MARK: - IOSAudioCapturePipeline & Format Signature

struct IOSAudioFormatSignature: Equatable, Sendable {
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

    func matches(sampleRate: Double, tolerance: Double = 1.0) -> Bool {
        abs(self.sampleRate - sampleRate) <= tolerance
    }
}

final class IOSAudioCapturePipeline {
    struct ProcessOutput: Equatable {
        var chunks24k: [AudioPCMChunk]
        var levelFrame: AudioLevelFrame?
        var shouldAttemptSilentRecovery: Bool
    }

    struct FlushOutput: Equatable {
        var pcm16kData: Data
        var remaining24kChunk: AudioPCMChunk?
        var hasAudibleSignal: Bool
        var maxPCM16kAbsSample: Int
    }

    private final class SingleUseBufferBox: @unchecked Sendable {
        var buffer: AVAudioPCMBuffer?

        init(_ buffer: AVAudioPCMBuffer) {
            self.buffer = buffer
        }
    }

    static let chunkBytes24k = 4_800
    static let maxPCM16kBytes = 24 * 1024 * 1024
    static let minimumAudiblePCM16Peak = 8
    static let zeroInputFloatThreshold: Float = 1e-6
    static let sustainedZeroBufferThreshold = 12

    private(set) var inputSignature: IOSAudioFormatSignature
    private let format24k: AVAudioFormat
    private let format16k: AVAudioFormat
    private var converter24k: AVAudioConverter
    private var converter16k: AVAudioConverter
    private var spectrumAnalyzer: IOSSpectrumAnalyzer

    private var pending24kData = Data()
    private var pcm16kData = Data()
    private(set) var maxPCM16kAbsSample: Int = 0
    private(set) var consecutiveZeroInputBuffers: Int = 0
    private(set) var didTriggerZeroInputRecovery: Bool = false

    init(inputFormat: AVAudioFormat) throws {
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw VoiceInputError.audioEngineFailure("当前麦克风输入格式无效。")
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
              ) else {
            throw VoiceInputError.audioEngineFailure("无法创建目标 PCM 格式。")
        }

        let (c24, c16) = try Self.makeConverters(from: inputFormat, format24k: format24k, format16k: format16k)

        self.inputSignature = IOSAudioFormatSignature(format: inputFormat)
        self.format24k = format24k
        self.format16k = format16k
        self.converter24k = c24
        self.converter16k = c16
        self.spectrumAnalyzer = IOSSpectrumAnalyzer(sampleRate: inputFormat.sampleRate)
    }

    func rebuildConvertersIfNeeded(for format: AVAudioFormat) throws {
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw VoiceInputError.audioEngineFailure("当前麦克风输入格式无效。")
        }
        let incoming = IOSAudioFormatSignature(format: format)
        guard incoming != inputSignature else { return }

        let (c24, c16) = try Self.makeConverters(from: format, format24k: format24k, format16k: format16k)
        converter24k = c24
        converter16k = c16
        spectrumAnalyzer = IOSSpectrumAnalyzer(sampleRate: format.sampleRate)
        inputSignature = incoming
    }

    func resetForNewCapture() {
        converter24k.reset()
        converter16k.reset()
        pending24kData.removeAll(keepingCapacity: false)
        pcm16kData.removeAll(keepingCapacity: false)
        spectrumAnalyzer.reset()
        maxPCM16kAbsSample = 0
        consecutiveZeroInputBuffers = 0
        didTriggerZeroInputRecovery = false
    }

    func processBuffer(
        _ buffer: AVAudioPCMBuffer,
        elapsed: TimeInterval,
        shouldEmitLevel: Bool
    ) -> ProcessOutput {
        guard buffer.frameLength > 0 else {
            return ProcessOutput(chunks24k: [], levelFrame: nil, shouldAttemptSilentRecovery: false)
        }

        try? rebuildConvertersIfNeeded(for: buffer.format)

        let inputPeak = Self.peakFloatAmplitude(in: buffer)
        if inputPeak < Self.zeroInputFloatThreshold {
            consecutiveZeroInputBuffers += 1
        } else {
            consecutiveZeroInputBuffers = 0
        }

        var chunks24k: [AudioPCMChunk] = []
        if let data24k = convertBuffer(buffer, using: converter24k, outputFormat: format24k) {
            pending24kData.append(data24k)
            while pending24kData.count >= Self.chunkBytes24k {
                let slice = Data(pending24kData.prefix(Self.chunkBytes24k))
                pending24kData.removeFirst(Self.chunkBytes24k)
                chunks24k.append(AudioPCMChunk(pcm16Data: slice, sampleRate: 24_000))
            }
        }

        if let data16k = convertBuffer(buffer, using: converter16k, outputFormat: format16k) {
            let chunkPeak = Self.maxAbsInt16(in: data16k)
            if chunkPeak > maxPCM16kAbsSample {
                maxPCM16kAbsSample = chunkPeak
            }
            let remaining = Self.maxPCM16kBytes - pcm16kData.count
            if remaining > 0 {
                pcm16kData.append(data16k.prefix(remaining))
            }
        }

        var shouldRecover = false
        if !didTriggerZeroInputRecovery,
           consecutiveZeroInputBuffers >= Self.sustainedZeroBufferThreshold,
           maxPCM16kAbsSample < Self.minimumAudiblePCM16Peak {
            didTriggerZeroInputRecovery = true
            shouldRecover = true
        }

        let levelFrame = shouldEmitLevel
            ? spectrumAnalyzer.analyze(buffer: buffer, duration: elapsed)
            : nil

        return ProcessOutput(
            chunks24k: chunks24k,
            levelFrame: levelFrame,
            shouldAttemptSilentRecovery: shouldRecover
        )
    }

    func flushAndReset() -> FlushOutput {
        let remaining24k = pending24kData.isEmpty
            ? nil
            : AudioPCMChunk(pcm16Data: pending24kData, sampleRate: 24_000)
        let result16k = pcm16kData
        let peak = maxPCM16kAbsSample
        let audible = !result16k.isEmpty && peak >= Self.minimumAudiblePCM16Peak
        resetForNewCapture()

        return FlushOutput(
            pcm16kData: result16k,
            remaining24kChunk: remaining24k,
            hasAudibleSignal: audible,
            maxPCM16kAbsSample: peak
        )
    }

    private static func makeConverters(
        from inputFormat: AVAudioFormat,
        format24k: AVAudioFormat,
        format16k: AVAudioFormat
    ) throws -> (AVAudioConverter, AVAudioConverter) {
        guard let c24 = AVAudioConverter(from: inputFormat, to: format24k),
              let c16 = AVAudioConverter(from: inputFormat, to: format16k) else {
            throw VoiceInputError.audioEngineFailure("无法初始化音频转换器。")
        }
        c24.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        c16.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        return (c24, c16)
    }

    private func convertBuffer(
        _ inputBuffer: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        outputFormat: AVAudioFormat
    ) -> Data? {
        let ratio = outputFormat.sampleRate / inputBuffer.format.sampleRate
        let capacity = max(64, AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 32)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return nil
        }

        let box = SingleUseBufferBox(inputBuffer)
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if let nextBuffer = box.buffer {
                box.buffer = nil
                outStatus.pointee = .haveData
                return nextBuffer
            }
            outStatus.pointee = .noDataNow
            return nil
        }

        guard conversionError == nil,
              status != .error,
              outputBuffer.frameLength > 0,
              let int16Data = outputBuffer.int16ChannelData else {
            return nil
        }

        let byteCount = Int(outputBuffer.frameLength) * MemoryLayout<Int16>.size
        return Data(bytes: int16Data[0], count: byteCount)
    }

    private static func peakFloatAmplitude(in buffer: AVAudioPCMBuffer) -> Float {
        let frames = Int(buffer.frameLength)
        let channels = max(1, Int(buffer.format.channelCount))
        guard frames > 0 else { return 0 }

        var peak: Float = 0
        if let floatData = buffer.floatChannelData {
            for ch in 0..<channels {
                let ptr = floatData[ch]
                for i in 0..<frames {
                    let a = abs(ptr[i])
                    if a > peak { peak = a }
                }
            }
        } else if let int16Data = buffer.int16ChannelData {
            let scale: Float = 1.0 / Float(Int16.max)
            for ch in 0..<channels {
                let ptr = int16Data[ch]
                for i in 0..<frames {
                    let a = abs(Float(ptr[i]) * scale)
                    if a > peak { peak = a }
                }
            }
        }
        return peak
    }

    private static func maxAbsInt16(in data: Data) -> Int {
        data.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: Int16.self)
            var peak = 0
            for sample in buf {
                let value = sample == Int16.min ? Int(Int16.max) : abs(Int(sample))
                if value > peak { peak = value }
            }
            return peak
        }
    }
}

final class IOSSpectrumAnalyzer {
    private static let fftSize = 512
    private static let log2N = vDSP_Length(9)
    private static let bandCount = 9

    private let sampleRate: Double
    private let fftSetup: FFTSetup?
    private let window: [Float]
    private var smoothedRMS: Float = 0
    private var smoothedBands: [Float]
    private let bandEdgesHz: [(low: Double, high: Double)] = [
        (80, 160),
        (160, 300),
        (300, 500),
        (500, 800),
        (800, 1250),
        (1250, 1900),
        (1900, 2800),
        (2800, 4200),
        (4200, 6500)
    ]

    init(sampleRate: Double) {
        self.sampleRate = max(sampleRate, 8_000)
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

    func reset() {
        smoothedRMS = 0
        smoothedBands = [Float](repeating: 0, count: Self.bandCount)
    }

    func analyze(buffer: AVAudioPCMBuffer, duration: TimeInterval) -> AudioLevelFrame {
        guard buffer.frameLength > 0 else {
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

    private let bandGains: [Float] = [1.0, 1.05, 1.15, 1.25, 1.4, 1.6, 1.85, 2.15, 2.5]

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
            var totalEnergy: Float = 0
            for bin in lowBin...highBin {
                totalEnergy += magnitudes[bin] * normScale
            }
            let gain = index < bandGains.count ? bandGains[index] : 1.0
            let amplitude = sqrt(max(0, totalEnergy)) * 4.0 * gain
            bands[index] = normalizeAmplitudeToUnit(amplitude, floorDB: -56, ceilingDB: -10)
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
