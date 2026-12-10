import AVFoundation
import CoreAudio
import Foundation
import os
import XCTest
@testable import VoiceInput

final class AudioRecordingServiceTests: XCTestCase {
    func testSharedCoreAudioCaptureProducesValidWAVChunksAndLevels() async throws {
        let deviceID: AudioDeviceID = 999
        let asbd = AudioStreamBasicDescription(
            mSampleRate: 24_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let keeper = FakeLiveInputCaptureKeeper(deviceID: deviceID, asbd: asbd)
        let service = AudioRecordingService(
            sharedInputKeeper: keeper,
            deviceIDResolver: { _ in deviceID },
            micAuthorizationProvider: { true }
        )

        let capturedLevels = OSAllocatedUnfairLock(initialState: [AudioLevelFrame]())
        let capturedChunks = OSAllocatedUnfairLock(initialState: [AudioPCMChunk]())

        let levelTask = Task {
            for await frame in service.audioLevelStream {
                capturedLevels.withLock { $0.append(frame) }
            }
        }
        let chunkTask = Task {
            for await chunk in service.pcmChunkStream {
                capturedChunks.withLock { $0.append(chunk) }
            }
        }
        try await Task.sleep(for: .milliseconds(20))

        try await service.startRecording(deviceUID: nil)
        XCTAssertEqual(service.lastCapturePathDescription, "直通预热/24kHz")
        XCTAssertEqual(keeper.attachCount, 1)

        // Feed 0.5s of synthetic 24 kHz mono Float32 sine wave (10 chunks of 1200 frames = 50ms each).
        keeper.emitSineWave(sampleRate: 24_000, channels: 1, framesPerChunk: 1_200, chunkCount: 10)
        try await Task.sleep(for: .milliseconds(80))

        let result = try await service.stopRecording()
        levelTask.cancel()
        chunkTask.cancel()

        XCTAssertEqual(keeper.detachCount, 1)
        XCTAssertEqual(result.sampleRate, 16_000)
        XCTAssertGreaterThan(result.duration, 0.45)
        XCTAssertLessThan(result.duration, 0.55)
        XCTAssertEqual(String(decoding: result.wavData.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertFalse(capturedLevels.withLock { $0.isEmpty })
        XCTAssertFalse(capturedChunks.withLock { $0.isEmpty })
        XCTAssertGreaterThan(capturedLevels.withLock { $0.map(\.rms).max() ?? 0 }, 0.05)
    }

    func testStopRecordingRejectsSubMinimumAudioDurationEvenAfterLongWallClock() async throws {
        let deviceID: AudioDeviceID = 999
        let asbd = AudioStreamBasicDescription(
            mSampleRate: 24_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let keeper = FakeLiveInputCaptureKeeper(deviceID: deviceID, asbd: asbd)
        let service = AudioRecordingService(
            sharedInputKeeper: keeper,
            deviceIDResolver: { _ in deviceID },
            micAuthorizationProvider: { true }
        )

        try await service.startRecording(deviceUID: nil)
        // Wait longer than minimumRecordingDuration (0.25s) while delivering only 0.08s of actual PCM.
        try await Task.sleep(for: .milliseconds(300))
        keeper.emitSineWave(sampleRate: 24_000, channels: 1, framesPerChunk: 1_920, chunkCount: 1)

        do {
            _ = try await service.stopRecording()
            XCTFail("Expected recordingTooShort for 0.08s PCM")
        } catch let error as VoiceInputError {
            XCTAssertEqual(error, .recordingTooShort)
        }
    }

    func testStopRecordingRejectsEmptyAudioAfterMinimumWallClock() async throws {
        let deviceID: AudioDeviceID = 999
        let asbd = AudioStreamBasicDescription(
            mSampleRate: 24_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let keeper = FakeLiveInputCaptureKeeper(deviceID: deviceID, asbd: asbd)
        let service = AudioRecordingService(
            sharedInputKeeper: keeper,
            deviceIDResolver: { _ in deviceID },
            micAuthorizationProvider: { true }
        )

        try await service.startRecording(deviceUID: nil)
        try await Task.sleep(for: .milliseconds(300))

        do {
            _ = try await service.stopRecording()
            XCTFail("Expected emptyAudioData when zero buffers arrive")
        } catch let error as VoiceInputError {
            XCTAssertEqual(error, .emptyAudioData)
        }
    }

    func testCoreAudioBufferCopyFormats() throws {
        // 1. 1-ch 24 kHz Float32
        var monoASBD = AudioStreamBasicDescription(
            mSampleRate: 24_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let monoFmt = try XCTUnwrap(AVAudioFormat(streamDescription: &monoASBD))
        var monoSamples: [Float] = [0.25, -0.5, 0.75, -0.125]
        let monoBuffer = monoSamples.withUnsafeMutableBytes { raw in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return withUnsafePointer(to: &abl) { ptr in
                CoreAudioBufferCopy.makePCMBuffer(from: ptr, format: monoFmt, asbd: monoASBD)
            }
        }
        let copiedMono = try XCTUnwrap(monoBuffer)
        XCTAssertEqual(copiedMono.frameLength, 4)
        XCTAssertEqual(copiedMono.floatChannelData?[0][2] ?? 0, 0.75, accuracy: 0.0001)

        // 2. 2-ch interleaved Float32
        var interleavedASBD = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let interleavedFmt = try XCTUnwrap(AVAudioFormat(streamDescription: &interleavedASBD))
        var stereoSamples: [Float] = [0.1, -0.1, 0.2, -0.2, 0.3, -0.3]
        let stereoBuffer = stereoSamples.withUnsafeMutableBytes { raw in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return withUnsafePointer(to: &abl) { ptr in
                CoreAudioBufferCopy.makePCMBuffer(from: ptr, format: interleavedFmt, asbd: interleavedASBD)
            }
        }
        XCTAssertEqual(stereoBuffer?.frameLength, 3)

        // 3. 2-ch non-interleaved Float32
        var nonInterleavedASBD = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let nonInterleavedFmt = try XCTUnwrap(AVAudioFormat(streamDescription: &nonInterleavedASBD))
        var leftSamples: [Float] = [0.4, 0.5]
        var rightSamples: [Float] = [-0.4, -0.5]
        let nonInterleavedBuffer: AVAudioPCMBuffer? = leftSamples.withUnsafeMutableBytes { leftRaw in
            rightSamples.withUnsafeMutableBytes { rightRaw in
                let ablPtr = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(ablPtr.unsafeMutablePointer) }
                ablPtr[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(leftRaw.count), mData: leftRaw.baseAddress)
                ablPtr[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(rightRaw.count), mData: rightRaw.baseAddress)
                return CoreAudioBufferCopy.makePCMBuffer(from: ablPtr.unsafePointer, format: nonInterleavedFmt, asbd: nonInterleavedASBD)
            }
        }
        let copiedNonInterleaved = try XCTUnwrap(nonInterleavedBuffer)
        XCTAssertEqual(copiedNonInterleaved.frameLength, 2)
        XCTAssertEqual(copiedNonInterleaved.floatChannelData?[0][1] ?? 0, 0.5, accuracy: 0.0001)
        XCTAssertEqual(copiedNonInterleaved.floatChannelData?[1][1] ?? 0, -0.5, accuracy: 0.0001)

        // 4. Int16 interleaved 16 kHz
        var int16ASBD = AudioStreamBasicDescription(
            mSampleRate: 16_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        let int16Fmt = try XCTUnwrap(AVAudioFormat(streamDescription: &int16ASBD))
        var int16Samples: [Int16] = [1000, -2000, 3000]
        let int16Buffer = int16Samples.withUnsafeMutableBytes { raw in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return withUnsafePointer(to: &abl) { ptr in
                CoreAudioBufferCopy.makePCMBuffer(from: ptr, format: int16Fmt, asbd: int16ASBD)
            }
        }
        let copiedInt16 = try XCTUnwrap(int16Buffer)
        XCTAssertEqual(copiedInt16.frameLength, 3)
        XCTAssertEqual(copiedInt16.int16ChannelData?[0][1], -2000)

        // 5. 0-byte empty AudioBufferList returns nil safely
        var emptyABL = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil)
        )
        let emptyResult = withUnsafePointer(to: &emptyABL) { ptr in
            CoreAudioBufferCopy.makePCMBuffer(from: ptr, format: monoFmt, asbd: monoASBD)
        }
        XCTAssertNil(emptyResult)
    }

    func testInputKeeperKeepsProcessInputIdleUntilTapAttached() throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw XCTSkip("Microphone permission unavailable in this environment.")
        }
        let dev = Self.realDefaultInputDeviceID()
        guard dev != 0 else {
            throw XCTSkip("No real CoreAudio input device available in headless runner.")
        }
        let procObj = Self.realProcessObjectID()
        guard procObj != 0 else {
            throw XCTSkip("Could not resolve CoreAudio process object for current PID.")
        }

        let keeper = InputKeeper()
        defer { keeper.stopHolding() }

        XCTAssertTrue(keeper.startHolding(inputDeviceID: dev))
        Thread.sleep(forTimeInterval: 0.15)

        XCTAssertEqual(
            Self.coreAudioUInt32(dev, selector: kAudioDevicePropertyDeviceIsRunningSomewhere),
            1,
            "Input device should remain running to keep transport warm"
        )
        XCTAssertEqual(
            Self.coreAudioUInt32(procObj, selector: kAudioProcessPropertyIsRunningInput),
            0,
            "Process must not report running input while InputKeeper is idle"
        )

        let callbackCount = OSAllocatedUnfairLock(initialState: 0)
        let tapID = try XCTUnwrap(
            keeper.attachCaptureTap(deviceID: dev) { _ in
                callbackCount.withLock { $0 += 1 }
            }
        )
        Thread.sleep(forTimeInterval: 0.15)

        XCTAssertEqual(
            Self.coreAudioUInt32(procObj, selector: kAudioProcessPropertyIsRunningInput),
            1,
            "Process must report running input once capture tap is attached"
        )
        XCTAssertGreaterThan(callbackCount.withLock { $0 }, 0)

        keeper.detachCaptureTap(id: tapID)
        Thread.sleep(forTimeInterval: 0.1)

        XCTAssertEqual(
            Self.coreAudioUInt32(procObj, selector: kAudioProcessPropertyIsRunningInput),
            0,
            "Process must return to idle input immediately after capture tap detaches"
        )
        XCTAssertEqual(
            Self.coreAudioUInt32(dev, selector: kAudioDevicePropertyDeviceIsRunningSomewhere),
            1,
            "Device should remain warm after detaching capture tap"
        )

        keeper.stopHolding()
    }

    func testRecommendedStopTailDelayDistinguishesBluetoothAndLocalInputs() async throws {
        let deviceID: AudioDeviceID = 999
        let asbd = AudioStreamBasicDescription(
            mSampleRate: 24_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        let transportBox = OSAllocatedUnfairLock(initialState: UInt32(kAudioDeviceTransportTypeBluetooth))
        let keeper = FakeLiveInputCaptureKeeper(deviceID: deviceID, asbd: asbd)
        let service = AudioRecordingService(
            sharedInputKeeper: keeper,
            deviceIDResolver: { _ in deviceID },
            deviceTransportTypeResolver: { _ in transportBox.withLock { $0 } },
            micAuthorizationProvider: { true }
        )

        XCTAssertEqual(service.recommendedStopTailDelay, 0, accuracy: 0.0001)

        try await service.startRecording(deviceUID: nil)
        XCTAssertEqual(service.recommendedStopTailDelay, AudioRecordingService.bluetoothStopTailDelay, accuracy: 0.0001)
        keeper.emitSineWave(sampleRate: 24_000, channels: 1, framesPerChunk: 1_200, chunkCount: 8)
        try await Task.sleep(for: .milliseconds(50))
        _ = try await service.stopRecording()
        XCTAssertEqual(service.recommendedStopTailDelay, 0, accuracy: 0.0001)

        transportBox.withLock { $0 = kAudioDeviceTransportTypeBuiltIn }
        try await service.startRecording(deviceUID: nil)
        XCTAssertEqual(service.recommendedStopTailDelay, AudioRecordingService.localMicStopTailDelay, accuracy: 0.0001)
        await service.cancelRecording()
        XCTAssertEqual(service.recommendedStopTailDelay, 0, accuracy: 0.0001)
    }

    func testStopRecordingAppendsTrailingSilenceToWAVWithoutInflatingReportedDuration() async throws {
        let deviceID: AudioDeviceID = 999
        let asbd = AudioStreamBasicDescription(
            mSampleRate: 24_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let keeper = FakeLiveInputCaptureKeeper(deviceID: deviceID, asbd: asbd)
        let service = AudioRecordingService(
            sharedInputKeeper: keeper,
            deviceIDResolver: { _ in deviceID },
            deviceTransportTypeResolver: { _ in kAudioDeviceTransportTypeBluetooth },
            micAuthorizationProvider: { true }
        )

        try await service.startRecording(deviceUID: nil)
        keeper.emitSineWave(sampleRate: 24_000, channels: 1, framesPerChunk: 1_200, chunkCount: 10)
        try await Task.sleep(for: .milliseconds(80))

        let result = try await service.stopRecording()
        XCTAssertGreaterThan(result.duration, 0.45)
        XCTAssertLessThan(result.duration, 0.55)

        let expectedSilenceBytes = Int((AudioRecordingService.trailingSilenceDuration * 16_000.0).rounded()) * MemoryLayout<Int16>.size
        XCTAssertEqual(expectedSilenceBytes, 5_120)
        XCTAssertGreaterThan(result.wavData.count, 44 + expectedSilenceBytes + 14_000)

        let trailingSlice = result.wavData.suffix(expectedSilenceBytes)
        XCTAssertTrue(trailingSlice.allSatisfy { $0 == 0 }, "WAV payload must end with zero-padded trailing silence")

        let audioRegion = result.wavData.dropFirst(44).dropLast(expectedSilenceBytes)
        XCTAssertTrue(audioRegion.contains { $0 != 0 }, "Captured speech region must preserve non-zero samples")
    }

    func testStaleInputKeeperDeviceDeathCallbackDoesNotReleaseNewlyHeldDevice() throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw XCTSkip("Microphone permission unavailable in this environment.")
        }
        let dev = Self.realDefaultInputDeviceID()
        guard dev != 0 else {
            throw XCTSkip("No real CoreAudio input device available in headless runner.")
        }

        let keeper = InputKeeper()
        defer { keeper.stopHolding() }

        let diedCount = OSAllocatedUnfairLock(initialState: 0)
        keeper.onDeviceDied = { _ in
            diedCount.withLock { $0 += 1 }
        }

        XCTAssertTrue(keeper.startHolding(inputDeviceID: dev))
        XCTAssertEqual(keeper.currentHeldDeviceID, dev)

        // Simulate a stale death callback arriving after switching from an older device ID.
        keeper.handleDeviceAliveChanged(for: dev &+ 999, isAlive: false)

        XCTAssertTrue(keeper.isHolding)
        XCTAssertEqual(keeper.currentHeldDeviceID, dev)
        XCTAssertEqual(diedCount.withLock { $0 }, 0)
    }

    private static func realDefaultInputDeviceID() -> AudioDeviceID {
        coreAudioUInt32(AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultInputDevice) ?? 0
    }

    private static func realProcessObjectID() -> AudioObjectID {
        var pid = getpid()
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var obj: AudioObjectID = 0
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &size,
            &obj
        )
        return status == noErr ? obj : 0
    }

    private static func coreAudioUInt32(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &val)
        return status == noErr ? val : nil
    }
}

private final class FakeLiveInputCaptureKeeper: LiveInputCaptureSharing, @unchecked Sendable {
    private struct State: Sendable {
        var heldDeviceID: AudioDeviceID
        var asbd: AudioStreamBasicDescription
        var tapID: UUID?
        var handler: (@Sendable (UnsafePointer<AudioBufferList>) -> Void)?
        var attachCount = 0
        var detachCount = 0
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(deviceID: AudioDeviceID, asbd: AudioStreamBasicDescription) {
        self.lock = OSAllocatedUnfairLock(initialState: State(heldDeviceID: deviceID, asbd: asbd))
    }

    var currentHeldDeviceID: AudioDeviceID {
        lock.withLock { $0.heldDeviceID }
    }

    var isHolding: Bool {
        lock.withLock { $0.heldDeviceID != 0 }
    }

    var attachCount: Int {
        lock.withLock { $0.attachCount }
    }

    var detachCount: Int {
        lock.withLock { $0.detachCount }
    }

    func currentInputStreamFormat(for deviceID: AudioDeviceID) -> AudioStreamBasicDescription? {
        lock.withLock { $0.heldDeviceID == deviceID ? $0.asbd : nil }
    }

    func attachCaptureTap(
        deviceID: AudioDeviceID,
        handler: @escaping @Sendable (UnsafePointer<AudioBufferList>) -> Void
    ) -> UUID? {
        lock.withLock { state in
            guard state.heldDeviceID == deviceID else { return nil }
            let id = UUID()
            state.tapID = id
            state.handler = handler
            state.attachCount += 1
            return id
        }
    }

    func detachCaptureTap(id: UUID) {
        lock.withLock { state in
            if state.tapID == id {
                state.tapID = nil
                state.handler = nil
                state.detachCount += 1
            }
        }
    }

    func emitSineWave(sampleRate: Double, channels: Int, framesPerChunk: Int, chunkCount: Int) {
        guard let handler = lock.withLock({ $0.handler }) else { return }
        for chunkIdx in 0..<chunkCount {
            var samples = [Float](repeating: 0, count: framesPerChunk * channels)
            let baseFrame = chunkIdx * framesPerChunk
            for frame in 0..<framesPerChunk {
                let t = Double(baseFrame + frame) / sampleRate
                let value = Float(0.35 * sin(2.0 * Double.pi * 440.0 * t))
                for ch in 0..<channels {
                    samples[frame * channels + ch] = value
                }
            }
            samples.withUnsafeMutableBytes { raw in
                var abl = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: UInt32(channels),
                        mDataByteSize: UInt32(raw.count),
                        mData: raw.baseAddress
                    )
                )
                withUnsafePointer(to: &abl) { ptr in
                    handler(ptr)
                }
            }
        }
    }
}
