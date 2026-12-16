import AudioToolbox
import CoreAudio
import Foundation
import os

/// Identifies a scoped hardware volume domain (`deviceID` + optional Bluetooth audio profile `'avcp'`).
struct OutputVolumeDomain: Hashable, Sendable {
    let deviceID: AudioDeviceID
    let profile: UInt32?
}

/// Monotonically increasing fencing token used to reject stale asynchronous volume writes.
struct VolumeFencingToken: Equatable, Comparable, Hashable, Sendable {
    let value: UInt64

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.value < rhs.value
    }
}

/// Active media attenuation lease pinning the authoritative pre-attenuation `baseVolume` to a domain.
struct VolumeAttenuationLease: Equatable, Sendable {
    let token: VolumeFencingToken
    let domain: OutputVolumeDomain
    let baseVolume: Float
}

/// Single-writer coordinator for all process writes to system output volume (`volm`/`vmvc`).
/// Serializes `MediaPlaybackController` and `StereoHFPVolumeController` writes behind one lock,
/// validates monotonic fencing tokens, and isolates volume snapshots by `(deviceID, profile)`.
final class OutputVolumeArbiter: SystemOutputVolumeControlling, @unchecked Sendable {
    private struct State: Sendable {
        var nextToken: UInt64 = 0
        var highestMediaToken: UInt64 = 0
        var highestStereoHFPToken: UInt64 = 0
        var activeAttenuationLease: VolumeAttenuationLease?
    }

    private let hardware: BluetoothAudioHardwareProviding
    private let listenerQueue = DispatchQueue(
        label: "com.shawn.voiceinput.audio.volumeArbiterListeners",
        qos: .userInitiated
    )
    // Lock ordering invariant: always acquire `writeLock` before `stateLock`, never the reverse.
    private let writeLock = NSLock()
    private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())

    init(hardware: BluetoothAudioHardwareProviding = CoreAudioBluetoothHardware.shared) {
        self.hardware = hardware
    }

    func defaultOutputDeviceID() -> AudioDeviceID {
        hardware.defaultOutputDeviceID()
    }

    func isDeviceAlive(deviceID: AudioDeviceID) -> Bool {
        deviceID != 0 && hardware.isAlive(deviceID)
    }

    func currentAudioProfile(deviceID: AudioDeviceID) -> UInt32? {
        deviceID != 0 ? hardware.currentAudioProfile(deviceID) : nil
    }

    func currentOutputVolume(deviceID: AudioDeviceID) -> Float? {
        guard deviceID != 0 else { return nil }
        if hardware.hasSettableVolume(deviceID, element: kAudioObjectPropertyElementMain) {
            return hardware.getChannelVolume(deviceID, element: kAudioObjectPropertyElementMain)
                ?? hardware.getVirtualMainVolume(deviceID)
        }
        if hardware.hasSettableVolume(deviceID, element: 1),
           hardware.hasSettableVolume(deviceID, element: 2) {
            if let left = hardware.getChannelVolume(deviceID, element: 1),
               let right = hardware.getChannelVolume(deviceID, element: 2) {
                return (left + right) * 0.5
            }
            return hardware.getVirtualMainVolume(deviceID)
        }
        if hardware.hasSettableVirtualMainVolume(deviceID) {
            return hardware.getVirtualMainVolume(deviceID)
        }
        return nil
    }

    @discardableResult
    func setOutputVolume(deviceID: AudioDeviceID, volume: Float) -> Bool {
        setOutputVolume(deviceID: deviceID, volume: volume, expectedProfile: nil)
    }

    @discardableResult
    func setOutputVolume(deviceID: AudioDeviceID, volume: Float, expectedProfile: UInt32?) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        return SystemAudioVolume.setOutputVolume(
            hardware: hardware,
            deviceID: deviceID,
            volume: volume,
            expectedProfile: expectedProfile
        )
    }

    func observeAudioProfileChange(
        deviceID: AudioDeviceID,
        onChange: @escaping @Sendable () -> Void
    ) -> (@Sendable () -> Void)? {
        guard deviceID != 0 else { return nil }
        let address = AudioObjectPropertyAddress(
            mSelector: BluetoothAudioProperty.currentAudioProfile,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard let token = hardware.addPropertyListener(
            objectID: deviceID,
            address: address,
            queue: listenerQueue,
            block: onChange
        ) else {
            return nil
        }
        return {
            token.invalidate()
        }
    }

    // MARK: - Media Attenuation Leases & Fenced Writes

    func beginMediaAttenuation(domain: OutputVolumeDomain, baseVolume: Float) -> VolumeAttenuationLease {
        stateLock.withLock { state in
            state.nextToken &+= 1
            state.highestMediaToken = state.nextToken
            let lease = VolumeAttenuationLease(
                token: VolumeFencingToken(value: state.nextToken),
                domain: domain,
                baseVolume: baseVolume
            )
            state.activeAttenuationLease = lease
            return lease
        }
    }

    func updateMediaAttenuation(lease: VolumeAttenuationLease, isHardwareAttenuated: Bool) {
        stateLock.withLock { state in
            guard lease.token.value >= state.highestMediaToken else { return }
            if isHardwareAttenuated {
                state.activeAttenuationLease = lease
            } else if state.activeAttenuationLease?.token == lease.token {
                state.activeAttenuationLease = nil
            }
        }
    }

    func releaseMediaAttenuation(token: VolumeFencingToken) {
        stateLock.withLock { state in
            if state.activeAttenuationLease?.token == token {
                state.activeAttenuationLease = nil
            }
        }
    }

    @discardableResult
    func writeMediaVolume(token: VolumeFencingToken, domain: OutputVolumeDomain, volume: Float) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        let isValid = stateLock.withLock { token.value >= $0.highestMediaToken }
        guard isValid else { return false }
        return SystemAudioVolume.setOutputVolume(
            hardware: hardware,
            deviceID: domain.deviceID,
            volume: volume,
            expectedProfile: domain.profile
        )
    }

    func restoreActiveMediaAttenuationSynchronously() {
        writeLock.lock()
        defer { writeLock.unlock() }
        let lease = stateLock.withLock { state -> VolumeAttenuationLease? in
            let current = state.activeAttenuationLease
            state.activeAttenuationLease = nil
            return current
        }
        guard let lease, hardware.isAlive(lease.domain.deviceID) else { return }
        _ = SystemAudioVolume.setOutputVolume(
            hardware: hardware,
            deviceID: lease.domain.deviceID,
            volume: lease.baseVolume,
            expectedProfile: lease.domain.profile
        )
    }

    // MARK: - Stereo HFP Coordination & Fenced Writes

    func issueStereoHFPToken() -> VolumeFencingToken {
        stateLock.withLock { state in
            state.nextToken &+= 1
            state.highestStereoHFPToken = state.nextToken
            return VolumeFencingToken(value: state.nextToken)
        }
    }

    func hasActiveMediaAttenuation(for deviceID: AudioDeviceID) -> Bool {
        stateLock.withLock { state in
            state.activeAttenuationLease?.domain.deviceID == deviceID
        }
    }

    func authoritativeBaseVolume(for deviceID: AudioDeviceID) -> Float? {
        stateLock.withLock { state in
            guard let lease = state.activeAttenuationLease,
                  lease.domain.deviceID == deviceID else {
                return nil
            }
            return lease.baseVolume
        }
    }

    @discardableResult
    func writeStereoHFPVolume(
        token: VolumeFencingToken,
        deviceID: AudioDeviceID,
        volume: Float,
        expectedProfile: UInt32?
    ) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        let isValid = stateLock.withLock { token.value >= $0.highestStereoHFPToken }
        guard isValid else { return false }
        return SystemAudioVolume.setOutputVolume(
            hardware: hardware,
            deviceID: deviceID,
            volume: volume,
            expectedProfile: expectedProfile
        )
    }

    @discardableResult
    func rebalanceStereoHFPIfDrifted(
        token: VolumeFencingToken,
        deviceID: AudioDeviceID,
        expectedProfile: UInt32?,
        preferredVolume: Float?
    ) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        let allowed = stateLock.withLock { state -> Bool in
            guard token.value >= state.highestStereoHFPToken else { return false }
            if let lease = state.activeAttenuationLease,
               lease.domain.deviceID == deviceID,
               expectedProfile == nil || lease.domain.profile == nil || lease.domain.profile == expectedProfile {
                return false
            }
            return true
        }
        guard allowed else { return false }
        return SystemAudioVolume.rebalanceIfDrifted(
            hardware: hardware,
            deviceID: deviceID,
            expectedProfile: expectedProfile,
            preferredVolume: preferredVolume
        )
    }
}
