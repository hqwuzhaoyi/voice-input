import Accelerate
@preconcurrency import AVFoundation
import Foundation

/// iOS microphone capture service built on `AVAudioSession` + `AVAudioEngine`.
/// Emits ~30 Hz normalized 9-bar level frames and 24 kHz mono PCM16 chunks, returning a 16 kHz WAV on stop.
final class IOSAudioRecordingService: AudioRecordingServicing, @unchecked Sendable {
    private static let maxPCM16kBytes = 24 * 1024 * 1024
    private static let chunkBytes24k = 4_800 // ~100 ms at 24 kHz mono Int16 (48,000 B/s)
    private static let levelEmitInterval: TimeInterval = 1.0 / 30.0
    private static let minimumRecordingDuration: TimeInterval = 0.25

    private let lock = NSLock()
    private var levelContinuations: [UUID: AsyncStream<AudioLevelFrame>.Continuation] = [:]
    private var chunkContinuations: [UUID: AsyncStream<AudioPCMChunk>.Continuation] = [:]
    private var activeSession: IOSCaptureSession?
    private var keepAlivePlayer: AVAudioPlayer?

    init() {}

    deinit {
        let session: IOSCaptureSession?
        let player: AVAudioPlayer?
        let levelValues: [AsyncStream<AudioLevelFrame>.Continuation]
        let chunkValues: [AsyncStream<AudioPCMChunk>.Continuation]

        lock.lock()
        session = activeSession
        activeSession = nil
        player = keepAlivePlayer
        keepAlivePlayer = nil
        levelValues = Array(levelContinuations.values)
        chunkValues = Array(chunkContinuations.values)
        levelContinuations.removeAll()
        chunkContinuations.removeAll()
        lock.unlock()

        session?.stopAndReset(discardBuffers: true)
        player?.stop()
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

    /// Starts a silent low-power `AVAudioSession` keep-alive loop so the iOS host app remains awake
    /// in the background when triggered by `VoiceInputKeyboard`.
    func prepareBackgroundSession() async throws {
        guard await Self.requestMicrophonePermission() else {
            throw VoiceInputError.microphonePermissionDenied
        }
        try Self.configureAudioSession()

        if existingKeepAlivePlaying() {
            return
        }

        let silentPCM = Data(count: 16_000 * MemoryLayout<Int16>.size)
        let silentWAV = WAVEncoder.encodePCM16(pcmData: silentPCM, sampleRate: 16_000, channels: 1)
        let player = try AVAudioPlayer(data: silentWAV)
        player.numberOfLoops = -1
        player.volume = 0.0001
        player.prepareToPlay()
        guard player.play() else {
            throw VoiceInputError.audioEngineFailure("无法启动后台语音会话。")
        }

        replaceKeepAlivePlayer(player)
    }

    func endBackgroundSession() async {
        let (player, hasActiveCapture) = takeKeepAlivePlayer()
        player?.stop()
        if !hasActiveCapture {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    private func existingKeepAlivePlaying() -> Bool {
        lock.withLock { keepAlivePlayer?.isPlaying == true }
    }

    private func replaceKeepAlivePlayer(_ player: AVAudioPlayer) {
        lock.withLock {
            keepAlivePlayer?.stop()
            keepAlivePlayer = player
        }
    }

    private func takeKeepAlivePlayer() -> (AVAudioPlayer?, Bool) {
        lock.withLock {
            let player = keepAlivePlayer
            keepAlivePlayer = nil
            return (player, activeSession != nil)
        }
    }

    func startRecording(deviceUID: String?) async throws {
        guard await Self.requestMicrophonePermission() else {
            throw VoiceInputError.microphonePermissionDenied
        }
        try Self.configureAudioSession(preferredInputUID: deviceUID)

        let previousSession = takeActiveSession()
        previousSession?.stopAndReset(discardBuffers: true)

        let session = try IOSCaptureSession(
            onLevelFrame: { [weak self] frame in
                self?.broadcastLevelFrame(frame)
            },
            onPCMChunk: { [weak self] chunk in
                self?.broadcastPCMChunk(chunk)
            }
        )
        setActiveSession(session)

        do {
            try session.start()
        } catch {
            clearActiveSessionIfMatching(session)
            session.stopAndReset(discardBuffers: true)
            throw error
        }
    }

    func stopRecording() async throws -> RecordingResult {
        guard let session = takeActiveSession() else {
            throw VoiceInputError.emptyAudioData
        }

        let captured = session.stopAndFlush()
        if let remaining24k = captured.remaining24kChunk {
            broadcastPCMChunk(remaining24k)
        }

        deactivateSessionIfIdle()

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
        let session = takeActiveSession()
        session?.stopAndReset(discardBuffers: true)
        deactivateSessionIfIdle()
    }

    // MARK: - Helpers

    private func deactivateSessionIfIdle() {
        let keepAliveRunning: Bool
        lock.lock()
        keepAliveRunning = keepAlivePlayer?.isPlaying == true
        lock.unlock()
        if !keepAliveRunning {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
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

    private func setActiveSession(_ session: IOSCaptureSession) {
        lock.lock()
        activeSession = session
        lock.unlock()
    }

    private func takeActiveSession() -> IOSCaptureSession? {
        lock.lock()
        let session = activeSession
        activeSession = nil
        lock.unlock()
        return session
    }

    private func clearActiveSessionIfMatching(_ session: IOSCaptureSession) {
        lock.lock()
        if activeSession === session {
            activeSession = nil
        }
        lock.unlock()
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
    private var tapInstalled = false
    private var startedUptime: TimeInterval = 0
    private var lastLevelEmittedUptime: TimeInterval = 0
    private var pending24kData = Data()
    private var pcm16kData = Data()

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
        startedUptime = ProcessInfo.processInfo.systemUptime
        lastLevelEmittedUptime = 0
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

    func stopAndFlush() -> StopResult {
        removeTapAndResetEngine()

        stateLock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = startedUptime > 0 ? max(0, now - startedUptime) : 0
        let remaining24k = pending24kData.isEmpty ? nil : AudioPCMChunk(pcm16Data: pending24kData, sampleRate: 24_000)
        pending24kData.removeAll(keepingCapacity: false)
        let result16k = pcm16kData
        pcm16kData.removeAll(keepingCapacity: false)
        stateLock.unlock()

        return StopResult(pcm16kData: result16k, remaining24kChunk: remaining24k, elapsedDuration: elapsed)
    }

    func stopAndReset(discardBuffers: Bool) {
        removeTapAndResetEngine()
        if discardBuffers {
            stateLock.lock()
            pending24kData.removeAll(keepingCapacity: false)
            pcm16kData.removeAll(keepingCapacity: false)
            stateLock.unlock()
        }
    }

    private func removeTapAndResetEngine() {
        let shouldTeardown: Bool
        stateLock.lock()
        shouldTeardown = !isStopped
        isStopped = true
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
        guard !isStopped else {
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
