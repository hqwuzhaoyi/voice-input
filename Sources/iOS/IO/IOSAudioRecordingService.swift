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
    }

    deinit {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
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

        let existing = lock.withLock { () -> IOSCaptureSession? in
            warmStandbyEnabled = true
            return warmSession
        }

        if let existing {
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

        let currentRouteInputUID = AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid
        let requestedPreferredSwitch = deviceUID.map { !$0.isEmpty && $0 != currentRouteInputUID } ?? false

        if !requestedPreferredSwitch, let existingWarm = lock.withLock({ warmSession }) {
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
                try AVAudioSession.sharedInstance().setActive(true)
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
        switch disposition {
        case .keepWarm(let session):
            captured = session.endCaptureAndFlush()
            Self.logger.notice("stopRecording flushed while keeping warm standby engine elapsed=\(captured.elapsedDuration)")
        case .teardown(let session):
            captured = session.stopAndFlush()
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            Self.logger.notice("stopRecording tore down engine elapsed=\(captured.elapsedDuration)")
        }

        if let remaining24k = captured.remaining24kChunk {
            broadcastPCMChunk(remaining24k)
        }

        guard captured.elapsedDuration >= Self.minimumRecordingDuration else {
            throw VoiceInputError.recordingTooShort
        }
        guard !captured.pcm16kData.isEmpty else {
            throw VoiceInputError.emptyAudioData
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
            }
        )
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
    }

    private final class SingleUseBufferBox: @unchecked Sendable {
        var buffer: AVAudioPCMBuffer?

        init(_ buffer: AVAudioPCMBuffer) {
            self.buffer = buffer
        }
    }

    private let stateLock = NSLock()
    private let engine: AVAudioEngine
    private let inputFormat: AVAudioFormat
    private let format24k: AVAudioFormat
    private let format16k: AVAudioFormat
    private let converter24k: AVAudioConverter
    private let converter16k: AVAudioConverter
    private let spectrumAnalyzer: IOSSpectrumAnalyzer

    private let onLevelFrame: @Sendable (AudioLevelFrame) -> Void
    private let onPCMChunk: @Sendable (AudioPCMChunk) -> Void

    private var isStopped = false
    private var isCapturing = false
    private var tapInstalled = false
    private var startedUptime: TimeInterval = 0
    private var lastLevelEmittedUptime: TimeInterval = 0
    private var pending24kData = Data()
    private var pcm16kData = Data()

    var isEngineRunning: Bool {
        engine.isRunning
    }

    init(
        onLevelFrame: @escaping @Sendable (AudioLevelFrame) -> Void,
        onPCMChunk: @escaping @Sendable (AudioPCMChunk) -> Void
    ) throws {
        let engine = AVAudioEngine()
        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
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

        guard let converter24k = AVAudioConverter(from: inputFormat, to: format24k),
              let converter16k = AVAudioConverter(from: inputFormat, to: format16k) else {
            throw VoiceInputError.audioEngineFailure("无法初始化音频转换器。")
        }

        converter24k.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        converter16k.sampleRateConverterQuality = AVAudioQuality.high.rawValue

        self.engine = engine
        self.inputFormat = inputFormat
        self.format24k = format24k
        self.format16k = format16k
        self.converter24k = converter24k
        self.converter16k = converter16k
        self.spectrumAnalyzer = IOSSpectrumAnalyzer(sampleRate: inputFormat.sampleRate)
        self.onLevelFrame = onLevelFrame
        self.onPCMChunk = onPCMChunk
    }

    func start() throws {
        let tapFrames = AVAudioFrameCount(max(512, Int(inputFormat.sampleRate * 0.032)))
        stateLock.lock()
        isStopped = false
        tapInstalled = true
        stateLock.unlock()

        engine.inputNode.installTap(onBus: 0, bufferSize: tapFrames, format: inputFormat) { [weak self] buffer, _ in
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

    func beginCapture() {
        stateLock.lock()
        startedUptime = ProcessInfo.processInfo.systemUptime
        lastLevelEmittedUptime = 0
        pending24kData.removeAll(keepingCapacity: false)
        pcm16kData.removeAll(keepingCapacity: false)
        spectrumAnalyzer.reset()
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
        let remaining24k = pending24kData.isEmpty ? nil : AudioPCMChunk(pcm16Data: pending24kData, sampleRate: 24_000)
        pending24kData.removeAll(keepingCapacity: false)
        let result16k = pcm16kData
        pcm16kData.removeAll(keepingCapacity: false)
        spectrumAnalyzer.reset()
        stateLock.unlock()

        return StopResult(pcm16kData: result16k, remaining24kChunk: remaining24k, elapsedDuration: elapsed)
    }

    func cancelCapture() {
        stateLock.lock()
        isCapturing = false
        startedUptime = 0
        lastLevelEmittedUptime = 0
        pending24kData.removeAll(keepingCapacity: false)
        pcm16kData.removeAll(keepingCapacity: false)
        spectrumAnalyzer.reset()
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
        let remaining24k = pending24kData.isEmpty ? nil : AudioPCMChunk(pcm16Data: pending24kData, sampleRate: 24_000)
        pending24kData.removeAll(keepingCapacity: false)
        let result16k = pcm16kData
        pcm16kData.removeAll(keepingCapacity: false)
        spectrumAnalyzer.reset()
        stateLock.unlock()

        return StopResult(pcm16kData: result16k, remaining24kChunk: remaining24k, elapsedDuration: elapsed)
    }

    func stopAndReset(discardBuffers: Bool) {
        removeTapAndResetEngine()
        if discardBuffers {
            stateLock.lock()
            isCapturing = false
            startedUptime = 0
            lastLevelEmittedUptime = 0
            pending24kData.removeAll(keepingCapacity: false)
            pcm16kData.removeAll(keepingCapacity: false)
            spectrumAnalyzer.reset()
            stateLock.unlock()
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

        var chunks24kToEmit: [AudioPCMChunk] = []
        var levelFrameToEmit: AudioLevelFrame?

        stateLock.lock()
        guard !isStopped, isCapturing else {
            stateLock.unlock()
            return
        }

        if let data24k = convertBuffer(buffer, using: converter24k, outputFormat: format24k) {
            pending24kData.append(data24k)
            while pending24kData.count >= IOSAudioRecordingService.chunkBytes24kLimit {
                let slice = Data(pending24kData.prefix(IOSAudioRecordingService.chunkBytes24kLimit))
                pending24kData.removeFirst(IOSAudioRecordingService.chunkBytes24kLimit)
                chunks24kToEmit.append(AudioPCMChunk(pcm16Data: slice, sampleRate: 24_000))
            }
        }

        if let data16k = convertBuffer(buffer, using: converter16k, outputFormat: format16k) {
            let remaining = IOSAudioRecordingService.maxPCM16kBytesLimit - pcm16kData.count
            if remaining > 0 {
                pcm16kData.append(data16k.prefix(remaining))
            }
        }

        let now = ProcessInfo.processInfo.systemUptime
        if lastLevelEmittedUptime == 0 || (now - lastLevelEmittedUptime) >= IOSAudioRecordingService.levelInterval {
            lastLevelEmittedUptime = now
            let elapsed = startedUptime > 0 ? max(0, now - startedUptime) : 0
            levelFrameToEmit = spectrumAnalyzer.analyze(buffer: buffer, duration: elapsed)
        }
        stateLock.unlock()

        for chunk in chunks24kToEmit {
            onPCMChunk(chunk)
        }
        if let frame = levelFrameToEmit {
            onLevelFrame(frame)
        }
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
