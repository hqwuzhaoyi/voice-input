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
    private let deviceIDResolver: @Sendable (String?) -> AudioDeviceID
    private let deviceTransportTypeResolver: @Sendable (AudioDeviceID) -> UInt32?
    private let micAuthorizationProvider: @Sendable () async -> Bool
    private var levelContinuations: [UUID: AsyncStream<AudioLevelFrame>.Continuation] = [:]
    private var chunkContinuations: [UUID: AsyncStream<AudioPCMChunk>.Continuation] = [:]
    private var activeSession: (any ActiveCaptureSession)?
    private var capturePathDescription: String = ""
    private var activeStopTailDelay: TimeInterval = 0

    init(
        sharedInputKeeper: (any LiveInputCaptureSharing)? = nil,
        deviceIDResolver: @escaping @Sendable (String?) -> AudioDeviceID = { AudioRecordingService.resolveTargetDeviceID(deviceUID: $0) },
        deviceTransportTypeResolver: @escaping @Sendable (AudioDeviceID) -> UInt32? = { AudioRecordingService.transportType(for: $0) },
        micAuthorizationProvider: @escaping @Sendable () async -> Bool = { await AudioRecordingService.ensureMicrophonePermission() }
    ) {
        self.sharedInputKeeper = sharedInputKeeper
        self.deviceIDResolver = deviceIDResolver
        self.deviceTransportTypeResolver = deviceTransportTypeResolver
        self.micAuthorizationProvider = micAuthorizationProvider
    }

    var lastCapturePathDescription: String {
        lock.withLock { capturePathDescription }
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

        let targetDeviceID = deviceIDResolver(deviceUID)
        let tailDelay = Self.stopTailDelay(forTransportType: deviceTransportTypeResolver(targetDeviceID))

        if let keeper = sharedInputKeeper,
           targetDeviceID != 0,
           keeper.isHolding,
           keeper.currentHeldDeviceID == targetDeviceID,
           let asbd = keeper.currentInputStreamFormat(for: targetDeviceID) {
            do {
                let sharedSession = try SharedCoreAudioCaptureSession(
                    keeper: keeper,
                    deviceID: targetDeviceID,
                    asbd: asbd,
                    onLevelFrame: onLevelFrame,
                    onPCMChunk: onPCMChunk
                )
                setActiveSession(sharedSession)
                do {
                    try sharedSession.start()
                    activateSystemInputMuteHandling()
                    setCapturePathDescription(sharedSession.pathDescription)
                    setActiveStopTailDelay(tailDelay)
                    return
                } catch {
                    clearActiveSessionIfMatching(sharedSession)
                    sharedSession.stopAndReset(discardBuffers: true)
                    AirbandEventLog.shared.log(
                        "SharedCoreAudioCapture start failed (\(error.localizedDescription)); falling back to AVAudioEngine"
                    )
                }
            } catch {
                AirbandEventLog.shared.log(
                    "SharedCoreAudioCapture init failed (\(error.localizedDescription)); falling back to AVAudioEngine"
                )
            }
        }

        let engineSession = try AVAudioEngineCaptureSession(
            deviceUID: deviceUID,
            onLevelFrame: onLevelFrame,
            onPCMChunk: onPCMChunk
        )

        setActiveSession(engineSession)

        do {
            try engineSession.start()
            activateSystemInputMuteHandling()
            setCapturePathDescription(engineSession.pathDescription)
            setActiveStopTailDelay(tailDelay)
        } catch {
            clearActiveSessionIfMatching(engineSession)
            engineSession.stopAndReset(discardBuffers: true)
            setActiveStopTailDelay(0)
            deactivateSystemInputMuteHandling()
            throw error
        }
    }

    func stopRecording() async throws -> RecordingResult {
        defer {
            setActiveStopTailDelay(0)
            deactivateSystemInputMuteHandling()
        }
        guard let session = takeActiveSession() else {
            throw VoiceInputError.emptyAudioData
        }

        let captured = session.stopAndFlush()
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
        setActiveStopTailDelay(0)
        deactivateSystemInputMuteHandling()
        let session = takeActiveSession()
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

    private func setActiveStopTailDelay(_ delay: TimeInterval) {
        lock.withLock {
            activeStopTailDelay = delay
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

    private static func resolveTargetDeviceID(deviceUID: String?) -> AudioDeviceID {
        if let deviceUID, !deviceUID.isEmpty {
            return audioDeviceID(forUID: deviceUID) ?? 0
        }
        return defaultInputDeviceID()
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
            if inputChannelCount(for: deviceID) > 0,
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

private final class AudioCaptureProcessor: @unchecked Sendable {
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

    let inputFormat: AVAudioFormat

    private let stateLock = NSLock()
    private let format24k: AVAudioFormat
    private let format16k: AVAudioFormat
    private let converter24k: AVAudioConverter
    private let converter16k: AVAudioConverter
    private let spectrumAnalyzer: SpectrumAnalyzer

    private let onLevelFrame: @Sendable (AudioLevelFrame) -> Void
    private let onPCMChunk: @Sendable (AudioPCMChunk) -> Void

    private var isStopped = false
    private var startedUptime: TimeInterval = 0
    private var lastLevelEmittedUptime: TimeInterval = 0
    private var pending24kData = Data()
    private var pcm16kData = Data()

    init(
        inputFormat: AVAudioFormat,
        onLevelFrame: @escaping @Sendable (AudioLevelFrame) -> Void,
        onPCMChunk: @escaping @Sendable (AudioPCMChunk) -> Void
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

        guard let converter24k = AVAudioConverter(from: inputFormat, to: format24k),
              let converter16k = AVAudioConverter(from: inputFormat, to: format16k)
        else {
            throw VoiceInputError.audioEngineFailure("无法初始化音频重采样转换器。")
        }

        converter24k.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        converter16k.sampleRateConverterQuality = AVAudioQuality.high.rawValue

        self.inputFormat = inputFormat
        self.format24k = format24k
        self.format16k = format16k
        self.converter24k = converter24k
        self.converter16k = converter16k
        self.spectrumAnalyzer = SpectrumAnalyzer(sampleRate: inputFormat.sampleRate)
        self.onLevelFrame = onLevelFrame
        self.onPCMChunk = onPCMChunk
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

    func stopAndFlush() -> StopResult {
        stateLock.lock()
        isStopped = true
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
        stateLock.unlock()

        return StopResult(
            pcm16kData: result16k,
            remaining24kChunk: remaining24k,
            elapsedDuration: elapsed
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
              status != .error
        else {
            return nil
        }

        return extractPCM16Bytes(from: outputBuffer)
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

private final class SharedCoreAudioCaptureSession: ActiveCaptureSession, @unchecked Sendable {
    let pathDescription: String

    private let keeper: any LiveInputCaptureSharing
    private let deviceID: AudioDeviceID
    private let asbd: AudioStreamBasicDescription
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
        let queue = processingQueue
        let proc = processor

        guard let tapID = keeper.attachCaptureTap(deviceID: deviceID, handler: { inputData in
            guard let pcmBuffer = CoreAudioBufferCopy.makePCMBuffer(
                from: inputData,
                format: proc.inputFormat,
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
    let pathDescription: String

    private let stateLock = NSLock()
    private let engine: AVAudioEngine
    private let processor: AudioCaptureProcessor
    private var tapInstalled = false
    private var isEngineStopped = false

    init(
        deviceUID: String?,
        onLevelFrame: @escaping @Sendable (AudioLevelFrame) -> Void,
        onPCMChunk: @escaping @Sendable (AudioPCMChunk) -> Void
    ) throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode

        if let deviceUID, !deviceUID.isEmpty {
            guard let deviceID = AudioRecordingService.deviceIDLookup(uid: deviceUID) else {
                throw VoiceInputError.audioEngineFailure("未找到指定的麦克风设备。")
            }
            guard let audioUnit = inputNode.audioUnit else {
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

        let inputFormat = inputNode.outputFormat(forBus: 0)
        self.engine = engine
        self.processor = try AudioCaptureProcessor(
            inputFormat: inputFormat,
            onLevelFrame: onLevelFrame,
            onPCMChunk: onPCMChunk
        )
        self.pathDescription = "AVAudioEngine/\(AudioCaptureProcessor.formatRateTag(inputFormat.sampleRate))"
    }

    func start() throws {
        let inputFormat = processor.inputFormat
        let tapFrameCount = AVAudioFrameCount(max(512, Int(inputFormat.sampleRate * 0.032)))
        let inputNode = engine.inputNode

        processor.prepareForStart()
        stateLock.withLock {
            isEngineStopped = false
            tapInstalled = true
        }

        let proc = processor
        inputNode.installTap(onBus: 0, bufferSize: tapFrameCount, format: inputFormat) { buffer, _ in
            proc.processIncomingBuffer(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
            // Stamp start time after engine.start() returns so HAL startup waits do not skew captured duration.
            processor.markStarted()
        } catch {
            stopAndReset(discardBuffers: true)
            throw VoiceInputError.audioEngineFailure(error.localizedDescription)
        }
    }

    func stopAndFlush() -> AudioCaptureProcessor.StopResult {
        removeTapAndResetEngine()
        return processor.stopAndFlush()
    }

    func stopAndReset(discardBuffers: Bool) {
        removeTapAndResetEngine()
        processor.markStopped(discardBuffers: discardBuffers)
    }

    private func removeTapAndResetEngine() {
        let shouldTeardown: Bool
        let hadTap: Bool
        stateLock.lock()
        shouldTeardown = !isEngineStopped
        isEngineStopped = true
        hadTap = tapInstalled
        tapInstalled = false
        stateLock.unlock()

        guard shouldTeardown else { return }
        if hadTap {
            engine.inputNode.removeTap(onBus: 0)
        }
        engine.stop()
        engine.reset()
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
