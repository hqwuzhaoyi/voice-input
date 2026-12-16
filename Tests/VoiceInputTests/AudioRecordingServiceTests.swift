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

    func testSharedCaptureFallbackReleasesKeeperAndRunsFallbackHandlerBeforeStartingEngine() async throws {
        let deviceID: AudioDeviceID = 999
        let asbd = Self.floatMonoASBD(sampleRate: 24_000)
        let keeper = FakeLiveInputCaptureKeeper(deviceID: deviceID, asbd: asbd)
        keeper.failAttachTap = true

        let format24k = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let driver = FakeAudioEngineDriver(format: format24k)
        let sequence = OSAllocatedUnfairLock(initialState: [String]())

        let service = AudioRecordingService(
            sharedInputKeeper: keeper,
            fallbackPreparationHandler: {
                sequence.withLock { $0.append("fallbackHandler") }
            },
            engineDriverFactory: {
                sequence.withLock { $0.append("makeDriver") }
                return driver
            },
            deviceIDResolver: { _ in deviceID },
            deviceTransportTypeResolver: { _ in kAudioDeviceTransportTypeBluetooth },
            deviceNameResolver: { _ in "Test AirPods" },
            micAuthorizationProvider: { true },
            firstFrameWatchdogDelay: 0
        )

        try await service.startRecording(deviceUID: nil)
        XCTAssertEqual(keeper.stopHoldingCount, 1)
        XCTAssertFalse(keeper.isHolding)
        XCTAssertEqual(sequence.withLock { $0 }, ["fallbackHandler", "makeDriver"])
        XCTAssertEqual(service.lastCapturePathDescription, "AVAudioEngine/24kHz")
        XCTAssertTrue(service.lastStartDiagnosticsSummary.contains("设备=Test AirPods(Bluetooth)"))
        XCTAssertTrue(service.lastStartDiagnosticsSummary.contains("回退=SharedCoreAudioCapture start failed"))

        driver.emitSineWave(sampleRate: 24_000, channels: 1, framesPerChunk: 1_200, chunkCount: 8)
        let result = try await service.stopRecording()
        XCTAssertGreaterThan(result.duration, 0.35)
    }

    func testBadDeviceError560227702RetriesWithFreshEngineAndSucceeds() async throws {
        let format24k = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let failingDriver = FakeAudioEngineDriver(format: format24k)
        failingDriver.startErrors = [NSError(domain: "com.apple.coreaudio.avfaudio", code: 560_227_702)]
        let healthyDriver = FakeAudioEngineDriver(format: format24k)

        let createdIndex = OSAllocatedUnfairLock(initialState: 0)
        let service = AudioRecordingService(
            engineDriverFactory: {
                let idx = createdIndex.withLock { val -> Int in
                    let cur = val
                    val += 1
                    return cur
                }
                return idx == 0 ? failingDriver : healthyDriver
            },
            deviceIDResolver: { _ in 888 },
            deviceTransportTypeResolver: { _ in kAudioDeviceTransportTypeBluetooth },
            deviceNameResolver: { _ in "AirPods Pro" },
            micAuthorizationProvider: { true },
            badDeviceRetryDelay: 0.02,
            firstFrameWatchdogDelay: 0
        )

        try await service.startRecording(deviceUID: nil)
        XCTAssertEqual(createdIndex.withLock { $0 }, 2)
        XCTAssertGreaterThanOrEqual(failingDriver.stopAndResetCalls, 1)
        XCTAssertTrue(healthyDriver.isRunning)
        XCTAssertTrue(service.lastStartDiagnosticsSummary.contains("重试=560227702"))

        healthyDriver.emitSineWave(sampleRate: 24_000, channels: 1, framesPerChunk: 1_200, chunkCount: 8)
        let result = try await service.stopRecording()
        XCTAssertGreaterThan(result.duration, 0.35)
    }

    func testDynamicFormatChangeAndConfigChangeRebuildConvertersAndCaptureWAV() async throws {
        let format24k = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let format16k = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let driver = FakeAudioEngineDriver(format: format24k)

        let service = AudioRecordingService(
            engineDriverFactory: { driver },
            deviceIDResolver: { _ in 777 },
            deviceTransportTypeResolver: { _ in kAudioDeviceTransportTypeBluetooth },
            deviceNameResolver: { _ in "AirPods Pro" },
            micAuthorizationProvider: { true },
            firstFrameWatchdogDelay: 0
        )

        try await service.startRecording(deviceUID: nil)
        driver.emitSineWave(sampleRate: 24_000, channels: 1, framesPerChunk: 1_200, chunkCount: 4)

        // Simulate route/format reconfiguration (24kHz -> 16kHz).
        driver.simulateConfigurationChange(newFormat: format16k)
        try await Task.sleep(for: .milliseconds(50))
        driver.emitSineWave(sampleRate: 16_000, channels: 1, framesPerChunk: 800, chunkCount: 6)

        let result = try await service.stopRecording()
        XCTAssertGreaterThan(result.duration, 0.45)
        XCTAssertTrue(service.lastStopDiagnosticsSummary.contains("configChanges=1"))
        XCTAssertEqual(service.lastCapturePathDescription, "AVAudioEngine/16kHz")
    }

    func testConverterErrorIncrementsCountAndResetsForRecovery() throws {
        let format24k = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let callCounter = OSAllocatedUnfairLock(initialState: 0)
        let processor = try AudioCaptureProcessor(
            inputFormat: format24k,
            onLevelFrame: { _ in },
            onPCMChunk: { _ in },
            converterErrorInjector: {
                let n = callCounter.withLock { v -> Int in
                    v += 1
                    return v
                }
                return n == 1
            }
        )

        processor.prepareForStart()
        processor.markStarted()

        let buffer = try XCTUnwrap(Self.makeSineBuffer(format: format24k, frameCount: 4_800))
        processor.processIncomingBuffer(buffer)

        let stopResult = processor.stopAndFlush(engineRunningAtStop: true)
        XCTAssertEqual(stopResult.diagnostics.convertErrorCount, 1)
        XCTAssertNotNil(stopResult.diagnostics.lastErrorDescription)
        XCTAssertFalse(stopResult.pcm16kData.isEmpty, "Retry after converter.reset() should recover PCM output")
    }

    func testFirstFrameWatchdogRebuildsSilentEngineAndRecoversCapture() async throws {
        let format24k = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let silentDriver = FakeAudioEngineDriver(format: format24k)
        let recoveredDriver = FakeAudioEngineDriver(format: format24k)
        let driverIndex = OSAllocatedUnfairLock(initialState: 0)

        let service = AudioRecordingService(
            engineDriverFactory: {
                let idx = driverIndex.withLock { val -> Int in
                    let cur = val
                    val += 1
                    return cur
                }
                return idx == 0 ? silentDriver : recoveredDriver
            },
            deviceIDResolver: { _ in 666 },
            deviceTransportTypeResolver: { _ in kAudioDeviceTransportTypeBluetooth },
            deviceNameResolver: { _ in "AirPods Pro" },
            micAuthorizationProvider: { true },
            firstFrameWatchdogDelay: 0.08
        )

        try await service.startRecording(deviceUID: nil)
        // Deliver zero frames on silentDriver and wait past watchdog delay.
        try await Task.sleep(for: .milliseconds(160))

        XCTAssertEqual(driverIndex.withLock { $0 }, 2)
        XCTAssertGreaterThanOrEqual(silentDriver.stopAndResetCalls, 1)
        XCTAssertTrue(recoveredDriver.isRunning)

        recoveredDriver.emitSineWave(sampleRate: 24_000, channels: 1, framesPerChunk: 1_200, chunkCount: 8)
        let result = try await service.stopRecording()
        XCTAssertGreaterThan(result.duration, 0.35)
        XCTAssertTrue(service.lastStopDiagnosticsSummary.contains("watchdog=1"))
    }

    func testEmptyAudioStopPopulatesDiagnosticsSummary() async throws {
        let format24k = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let driver = FakeAudioEngineDriver(format: format24k)

        let service = AudioRecordingService(
            engineDriverFactory: { driver },
            deviceIDResolver: { _ in 555 },
            deviceTransportTypeResolver: { _ in kAudioDeviceTransportTypeBluetooth },
            deviceNameResolver: { _ in "AirPods Pro" },
            micAuthorizationProvider: { true },
            firstFrameWatchdogDelay: 0
        )

        try await service.startRecording(deviceUID: nil)
        try await Task.sleep(for: .milliseconds(300))

        do {
            _ = try await service.stopRecording()
            XCTFail("Expected emptyAudioData")
        } catch let error as VoiceInputError {
            XCTAssertEqual(error, .emptyAudioData)
        }

        XCTAssertEqual(
            service.lastStopDiagnosticsSummary,
            "callbacks=0, frames=0, convErr=0, configChanges=0, running=true"
        )
    }

    private static func floatMonoASBD(sampleRate: Double) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    private static func makeSineBuffer(format: AVAudioFormat, frameCount: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return nil
        }
        buffer.frameLength = frameCount
        let channels = Int(format.channelCount)
        if let floatData = buffer.floatChannelData {
            for frame in 0..<Int(frameCount) {
                let sample = Float(0.35 * sin(2.0 * Double.pi * 440.0 * Double(frame) / format.sampleRate))
                for ch in 0..<channels {
                    floatData[ch][frame] = sample
                }
            }
        }
        return buffer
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
        var stopHoldingCount = 0
        var failAttachTap = false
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

    var stopHoldingCount: Int {
        lock.withLock { $0.stopHoldingCount }
    }

    var failAttachTap: Bool {
        get { lock.withLock { $0.failAttachTap } }
        set { lock.withLock { $0.failAttachTap = newValue } }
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
            if state.failAttachTap {
                return nil
            }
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

    func stopHolding() {
        lock.withLock { state in
            state.stopHoldingCount += 1
            state.heldDeviceID = 0
            state.tapID = nil
            state.handler = nil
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

private final class FakeAudioEngineDriver: AudioEngineDriving, @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var format: AVAudioFormat
        var isRunning = false
        var tapHandler: (@Sendable (AVAudioPCMBuffer) -> Void)?
        var configHandlers: [UUID: @Sendable () -> Void] = [:]
        var stopAndResetCalls = 0
        var removeTapCalls = 0
        var installTapCalls = 0
    }

    private let lock: OSAllocatedUnfairLock<State>
    private let errorsLock = OSAllocatedUnfairLock(initialState: [Error]())

    var startErrors: [Error] {
        get { errorsLock.withLock { $0 } }
        set { errorsLock.withLock { $0 = newValue } }
    }

    init(format: AVAudioFormat) {
        self.lock = OSAllocatedUnfairLock(initialState: State(format: format))
    }

    var isRunning: Bool {
        lock.withLock { $0.isRunning }
    }

    var currentInputFormat: AVAudioFormat {
        lock.withLock { $0.format }
    }

    var stopAndResetCalls: Int {
        lock.withLock { $0.stopAndResetCalls }
    }

    func setInputDevice(uid _: String) throws {}

    func installInputTap(bufferSize _: AVAudioFrameCount, handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        lock.withLock { state in
            state.tapHandler = handler
            state.installTapCalls += 1
        }
    }

    func removeInputTap() {
        lock.withLock { state in
            state.tapHandler = nil
            state.removeTapCalls += 1
        }
    }

    func prepareAndStart() throws {
        let nextError = errorsLock.withLock { errors -> Error? in
            guard !errors.isEmpty else { return nil }
            return errors.removeFirst()
        }
        if let nextError {
            throw nextError
        }
        lock.withLock { $0.isRunning = true }
    }

    func stopAndReset() {
        lock.withLock { state in
            state.isRunning = false
            state.stopAndResetCalls += 1
        }
    }

    func observeConfigurationChange(_ handler: @escaping @Sendable () -> Void) -> EngineObserverToken {
        let id = UUID()
        lock.withLock { $0.configHandlers[id] = handler }
        return EngineObserverToken { [weak self] in
            self?.lock.withLock { _ = $0.configHandlers.removeValue(forKey: id) }
        }
    }

    func simulateConfigurationChange(newFormat: AVAudioFormat? = nil) {
        let handlers = lock.withLock { state -> [@Sendable () -> Void] in
            if let newFormat {
                state.format = newFormat
            }
            state.isRunning = false
            return Array(state.configHandlers.values)
        }
        for handler in handlers {
            handler()
        }
    }

    func emitSineWave(sampleRate: Double, channels: Int, framesPerChunk: Int, chunkCount: Int) {
        let (handler, format) = lock.withLock { ($0.tapHandler, $0.format) }
        guard let handler else { return }
        for chunkIdx in 0..<chunkCount {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(framesPerChunk)) else {
                continue
            }
            buffer.frameLength = AVAudioFrameCount(framesPerChunk)
            if let floatData = buffer.floatChannelData {
                let baseFrame = chunkIdx * framesPerChunk
                for frame in 0..<framesPerChunk {
                    let t = Double(baseFrame + frame) / sampleRate
                    let value = Float(0.35 * sin(2.0 * Double.pi * 440.0 * t))
                    for ch in 0..<min(channels, Int(format.channelCount)) {
                        floatData[ch][frame] = value
                    }
                }
            }
            handler(buffer)
        }
    }
}
