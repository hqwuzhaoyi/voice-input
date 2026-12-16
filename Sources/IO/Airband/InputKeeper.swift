// Adapted from Airband by Kaeden Murphy (https://tangled.org/kaeden.codes/airband), MIT License.

import CoreAudio
import Foundation
import os

/// Allows `AudioRecordingService` to attach directly to an already-warm `InputKeeper` IOProc
/// so in-process recording starts immediately without tearing down or reopening Bluetooth SCO input.
protocol LiveInputCaptureSharing: AnyObject, Sendable {
    var currentHeldDeviceID: AudioDeviceID { get }
    var isHolding: Bool { get }
    func currentInputStreamFormat(for deviceID: AudioDeviceID) -> AudioStreamBasicDescription?
    func attachCaptureTap(
        deviceID: AudioDeviceID,
        handler: @escaping @Sendable (UnsafePointer<AudioBufferList>) -> Void
    ) -> UUID?
    func detachCaptureTap(id: UUID)
    func stopHolding()
}

/// Keeps an AirPods CoreAudio input device warm for <100ms mic startup by attaching a zero-stream
/// IOProc (both input and output disabled via `kAudioDevicePropertyIOProcStreamUsage`), enabling input
/// streams only while an in-process recording tap is attached so macOS never treats idle standby as live mic capture.
final class InputKeeper: LiveInputCaptureSharing, @unchecked Sendable {
    private struct CaptureSink: Sendable {
        let id: UUID
        let handler: @Sendable (UnsafePointer<AudioBufferList>) -> Void
    }

    private let lock = NSLock()
    private let opLock = NSLock()
    private let captureSinkLock = OSAllocatedUnfairLock<CaptureSink?>(initialState: nil)
    private let listenerQueue = DispatchQueue(label: "com.shawn.voiceinput.airband.inputKeeper", qos: .utility)

    private var heldDeviceID: AudioDeviceID = 0
    private var ioProcID: AudioDeviceIOProcID?
    private var aliveListener: CoreAudioListenerToken?
    private var deviceDiedHandler: (@Sendable (AudioDeviceID) -> Void)?

    var onDeviceDied: (@Sendable (AudioDeviceID) -> Void)? {
        get { lock.withLock { deviceDiedHandler } }
        set { lock.withLock { deviceDiedHandler = newValue } }
    }

    var isHolding: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ioProcID != nil && heldDeviceID != 0
    }

    var currentHeldDeviceID: AudioDeviceID {
        lock.lock()
        defer { lock.unlock() }
        return heldDeviceID
    }

    @discardableResult
    func startHolding(inputDeviceID: AudioDeviceID) -> Bool {
        opLock.lock()
        defer { opLock.unlock() }

        lock.lock()
        if heldDeviceID == inputDeviceID && ioProcID != nil {
            lock.unlock()
            return true
        }
        lock.unlock()

        stopHoldingLocked()

        guard inputDeviceID != 0 else { return false }

        var procID: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, inputDeviceID, nil) { [weak self] _, inInputData, _, _, _ in
            self?.dispatchInputData(inInputData)
        }
        guard createStatus == noErr, let validProcID = procID else {
            AirbandEventLog.shared.log("InputKeeper: AudioDeviceCreateIOProcIDWithBlock failed on device \(inputDeviceID) (\(createStatus))")
            return false
        }

        // Keep both input and output streams disabled while idle so macOS reports process input
        // idle and routes headset mic controls normally; attachCaptureTap enables input live on demand.
        guard setAllStreamsEnabled(deviceID: inputDeviceID, procID: validProcID, scope: kAudioDevicePropertyScopeInput, enabled: false),
              setAllStreamsEnabled(deviceID: inputDeviceID, procID: validProcID, scope: kAudioDevicePropertyScopeOutput, enabled: false)
        else {
            _ = AudioDeviceDestroyIOProcID(inputDeviceID, validProcID)
            return false
        }

        let startStatus = AudioDeviceStart(inputDeviceID, validProcID)
        guard startStatus == noErr else {
            AirbandEventLog.shared.log("InputKeeper: AudioDeviceStart failed on device \(inputDeviceID) (\(startStatus))")
            _ = AudioDeviceDestroyIOProcID(inputDeviceID, validProcID)
            return false
        }

        let aliveAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let token = CoreAudioBluetoothHardware.shared.addPropertyListener(
            objectID: inputDeviceID,
            address: aliveAddress,
            queue: listenerQueue
        ) { [weak self] in
            guard let self else { return }
            self.handleDeviceAliveChanged(
                for: inputDeviceID,
                isAlive: CoreAudioBluetoothHardware.shared.isAlive(inputDeviceID)
            )
        }

        lock.lock()
        heldDeviceID = inputDeviceID
        ioProcID = validProcID
        aliveListener = token
        lock.unlock()

        AirbandEventLog.shared.log("InputKeeper: holding input device \(inputDeviceID) with zero-stream IOProc")
        return true
    }

    func currentInputStreamFormat(for deviceID: AudioDeviceID) -> AudioStreamBasicDescription? {
        guard deviceID != 0 else { return nil }

        var asbd = AudioStreamBasicDescription()
        var foundFormat = false

        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        if AudioObjectGetPropertyDataSize(deviceID, &streamsAddr, 0, nil, &streamsSize) == noErr,
           streamsSize >= UInt32(MemoryLayout<AudioStreamID>.size) {
            let count = Int(streamsSize) / MemoryLayout<AudioStreamID>.size
            var streamIDs = [AudioStreamID](repeating: 0, count: count)
            if AudioObjectGetPropertyData(deviceID, &streamsAddr, 0, nil, &streamsSize, &streamIDs) == noErr,
               let firstStream = streamIDs.first {
                var virtualFormatAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioStreamPropertyVirtualFormat,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                if AudioObjectGetPropertyData(firstStream, &virtualFormatAddr, 0, nil, &asbdSize, &asbd) == noErr {
                    foundFormat = true
                }
            }
        }

        if !foundFormat {
            var streamFormatAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamFormat,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            if AudioObjectGetPropertyData(deviceID, &streamFormatAddr, 0, nil, &asbdSize, &asbd) == noErr {
                foundFormat = true
            }
        }

        guard foundFormat else { return nil }

        if asbd.mSampleRate <= 0 {
            asbd.mSampleRate = CoreAudioBluetoothHardware.shared.nominalSampleRate(deviceID)
        }

        guard asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0, asbd.mBytesPerFrame > 0 else {
            return nil
        }
        return asbd
    }

    func attachCaptureTap(
        deviceID: AudioDeviceID,
        handler: @escaping @Sendable (UnsafePointer<AudioBufferList>) -> Void
    ) -> UUID? {
        opLock.lock()
        defer { opLock.unlock() }

        lock.lock()
        let heldID = heldDeviceID
        let procID = ioProcID
        lock.unlock()

        guard heldID == deviceID, let validProcID = procID else { return nil }

        let id = UUID()
        captureSinkLock.withLock { $0 = CaptureSink(id: id, handler: handler) }

        guard setAllStreamsEnabled(
            deviceID: deviceID,
            procID: validProcID,
            scope: kAudioDevicePropertyScopeInput,
            enabled: true
        ) else {
            captureSinkLock.withLock { sink in
                if sink?.id == id { sink = nil }
            }
            AirbandEventLog.shared.log(
                "InputKeeper: enabling input stream failed on device \(deviceID); releasing zero-stream hold"
            )
            stopHoldingLocked()
            return nil
        }

        return id
    }

    func detachCaptureTap(id: UUID) {
        opLock.lock()
        defer { opLock.unlock() }

        let wasActive = captureSinkLock.withLock { sink -> Bool in
            guard sink?.id == id else { return false }
            sink = nil
            return true
        }
        guard wasActive else { return }

        lock.lock()
        let deviceID = heldDeviceID
        let procID = ioProcID
        lock.unlock()

        if let validProcID = procID, deviceID != 0 {
            _ = setAllStreamsEnabled(
                deviceID: deviceID,
                procID: validProcID,
                scope: kAudioDevicePropertyScopeInput,
                enabled: false
            )
        }
    }

    func stopHolding() {
        opLock.lock()
        defer { opLock.unlock() }
        stopHoldingLocked()
    }

    /// Ignores stale death notifications from a previously held device so switching headsets
    /// never releases a newly started IOProc.
    func handleDeviceAliveChanged(for deviceID: AudioDeviceID, isAlive: Bool) {
        guard !isAlive else { return }

        opLock.lock()
        let matchesCurrentHold: Bool = lock.withLock {
            heldDeviceID == deviceID && ioProcID != nil
        }
        guard matchesCurrentHold else {
            opLock.unlock()
            return
        }
        AirbandEventLog.shared.log("InputKeeper: device \(deviceID) died; releasing hold")
        stopHoldingLocked()
        opLock.unlock()

        onDeviceDied?(deviceID)
    }

    private func dispatchInputData(_ inInputData: UnsafePointer<AudioBufferList>) {
        guard let sink = captureSinkLock.withLock({ $0 }) else { return }
        sink.handler(inInputData)
    }

    private func stopHoldingLocked() {
        captureSinkLock.withLock { $0 = nil }

        lock.lock()
        let deviceID = heldDeviceID
        let procID = ioProcID
        let token = aliveListener
        heldDeviceID = 0
        ioProcID = nil
        aliveListener = nil
        lock.unlock()

        token?.invalidate()

        if let procID, deviceID != 0 {
            _ = AudioDeviceStop(deviceID, procID)
            _ = AudioDeviceDestroyIOProcID(deviceID, procID)
            AirbandEventLog.shared.log("InputKeeper: released input device \(deviceID)")
        }
    }

    deinit {
        stopHolding()
    }

    private func setAllStreamsEnabled(
        deviceID: AudioDeviceID,
        procID: AudioDeviceIOProcID,
        scope: AudioObjectPropertyScope,
        enabled: Bool
    ) -> Bool {
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(deviceID, &streamsAddr, 0, nil, &streamsSize)
        guard sizeStatus == noErr else {
            // Some scopes may legitimately have no streams property; treat empty as fine.
            return true
        }
        let streamCount = Int(streamsSize) / MemoryLayout<AudioStreamID>.size
        guard streamCount > 0 else { return true }

        // Layout of AudioHardwareIOProcStreamUsage:
        // offset 0: mIOProc (UnsafeMutableRawPointer, 8 bytes)
        // offset 8: mNumberStreams (UInt32, 4 bytes)
        // offset 12: mStreamIsOn[mNumberStreams] (UInt32[N], 4 * N bytes)
        let headerSize = MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size
        let totalSize = headerSize + streamCount * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: totalSize,
            alignment: MemoryLayout<UnsafeMutableRawPointer>.alignment
        )
        defer { raw.deallocate() }

        raw.initializeMemory(as: UInt8.self, repeating: 0, count: totalSize)
        raw.storeBytes(of: procID, toByteOffset: 0, as: AudioDeviceIOProcID.self)
        raw.storeBytes(of: UInt32(streamCount), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        if enabled {
            for index in 0..<streamCount {
                raw.storeBytes(
                    of: UInt32(1),
                    toByteOffset: headerSize + index * MemoryLayout<UInt32>.size,
                    as: UInt32.self
                )
            }
        }

        var usageAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOProcStreamUsage,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(deviceID, &usageAddr, 0, nil, UInt32(totalSize), raw)
        if status != noErr {
            AirbandEventLog.shared.log(
                "InputKeeper: AudioObjectSetPropertyData(kAudioDevicePropertyIOProcStreamUsage, scope=\(scope), enabled=\(enabled)) failed on device \(deviceID) (\(status))"
            )
            return false
        }
        return true
    }
}
