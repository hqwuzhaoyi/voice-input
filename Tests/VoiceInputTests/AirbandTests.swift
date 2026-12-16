import AVFoundation
import CoreAudio
import XCTest
@testable import VoiceInput

// MARK: - Test Doubles

final class MockBluetoothAudioHardware: BluetoothAudioHardwareProviding, @unchecked Sendable {
    let lock = NSLock()

    var alive: Bool = true
    var running: Bool = true
    var currentProfile: UInt32? = BluetoothAudioProfile.a2dp.rawValue
    var hasMainVolume: Bool = false
    var hasVirtualMainVolume: Bool = true
    var hasStereoChannels: Bool = true
    var channelVolumes: [AudioObjectPropertyElement: Float] = [1: 0.6, 2: 0.6]
    var virtualMainVolume: Float = 0.6
    var modelUID: String?

    var flipProfileAfterLeftWriteTo: UInt32?
    var failRightWriteWith: OSStatus = noErr

    var recordedChannelWrites: [(AudioObjectPropertyElement, Float)] = []
    var recordedVirtualWrites: [Float] = []
    var recordedBtfoWrites: [UInt32] = []
    var volumeHistory: [(Float, Float)] = []
    var listenerBlocks: [@Sendable () -> Void] = []

    func allDevices() -> [AudioDeviceID] { [100] }
    func defaultOutputDeviceID() -> AudioDeviceID { 100 }
    func defaultInputDeviceID() -> AudioDeviceID { 101 }
    func isAlive(_ deviceID: AudioDeviceID) -> Bool { lock.withLock { alive } }
    func isRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool { lock.withLock { running } }
    func transportType(_ deviceID: AudioDeviceID) -> UInt32? { kAudioDeviceTransportTypeBluetooth }
    func deviceName(_ deviceID: AudioDeviceID) -> String? { "Mock AirPods Pro" }
    func deviceUID(_ deviceID: AudioDeviceID) -> String? { "AA-BB-CC:output" }
    func deviceModelUID(_ deviceID: AudioDeviceID) -> String? { lock.withLock { modelUID } }
    func nominalSampleRate(_ deviceID: AudioDeviceID) -> Double { 48_000 }
    func streamCount(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int { 1 }
    func relatedDevices(_ deviceID: AudioDeviceID) -> [AudioDeviceID] { [101] }
    func stereoHFPSupported(_ deviceID: AudioDeviceID) -> Bool { true }
    func stereoHFPAllowed(_ deviceID: AudioDeviceID) -> Bool? { true }
    func stereoHFPEnabled(_ deviceID: AudioDeviceID) -> Bool { true }
    func isFormatSettable(_ deviceID: AudioDeviceID) -> Bool { true }

    func currentAudioProfile(_ deviceID: AudioDeviceID) -> UInt32? {
        lock.withLock { currentProfile }
    }

    @discardableResult
    func setBluetoothFormat(_ deviceID: AudioDeviceID, format: UInt32) -> OSStatus {
        lock.withLock { recordedBtfoWrites.append(format) }
        return noErr
    }

    func getVirtualMainVolume(_ deviceID: AudioDeviceID) -> Float? {
        lock.withLock { virtualMainVolume }
    }

    func hasSettableVirtualMainVolume(_ deviceID: AudioDeviceID) -> Bool {
        lock.withLock { hasVirtualMainVolume }
    }

    func hasSettableVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool {
        lock.withLock {
            if element == kAudioObjectPropertyElementMain { return hasMainVolume }
            if element == 1 || element == 2 { return hasStereoChannels }
            return false
        }
    }

    func getChannelVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Float? {
        lock.withLock { channelVolumes[element] }
    }

    func setChannelVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement, volume: Float) -> OSStatus {
        lock.withLock {
            if element == 2 && failRightWriteWith != noErr {
                return failRightWriteWith
            }
            channelVolumes[element] = volume
            recordedChannelWrites.append((element, volume))
            volumeHistory.append((channelVolumes[1] ?? 0, channelVolumes[2] ?? 0))
            if element == 1, let flipTo = flipProfileAfterLeftWriteTo {
                currentProfile = flipTo
                flipProfileAfterLeftWriteTo = nil
            }
            if let l = channelVolumes[1], let r = channelVolumes[2] {
                virtualMainVolume = (l + r) * 0.5
            }
            return noErr
        }
    }

    func setVirtualMainVolume(_ deviceID: AudioDeviceID, volume: Float) -> OSStatus {
        lock.withLock {
            virtualMainVolume = volume
            channelVolumes[1] = volume
            channelVolumes[2] = volume
            recordedVirtualWrites.append(volume)
            volumeHistory.append((volume, volume))
            return noErr
        }
    }

    func addPropertyListener(
        objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        queue: DispatchQueue,
        block: @escaping @Sendable () -> Void
    ) -> CoreAudioListenerToken? {
        lock.withLock {
            listenerBlocks.append(block)
        }
        return nil
    }

    func simulateBluetoothdLoudHFPVolumeSpike(left: Float, right: Float) {
        let blocks: [@Sendable () -> Void] = lock.withLock {
            currentProfile = BluetoothAudioProfile.sco.rawValue
            channelVolumes[1] = left
            channelVolumes[2] = right
            virtualMainVolume = (left + right) * 0.5
            return listenerBlocks
        }
        for b in blocks { b() }
    }

    func simulateVolumeChange(left: Float, right: Float) {
        let blocks: [@Sendable () -> Void] = lock.withLock {
            channelVolumes[1] = left
            channelVolumes[2] = right
            virtualMainVolume = (left + right) * 0.5
            return listenerBlocks
        }
        for b in blocks { b() }
    }

    func levels() -> (left: Float, right: Float) {
        lock.withLock { (channelVolumes[1] ?? -1, channelVolumes[2] ?? -1) }
    }
}

final class ScriptedHeadsetHardware: BluetoothAudioHardwareProviding, @unchecked Sendable {
    static let outputID: AudioDeviceID = 200
    static let inputID: AudioDeviceID = 201

    private let lock = NSLock()
    private let linkQueue = DispatchQueue(label: "test.scriptedHeadset.link")

    private var profile: BluetoothAudioProfile = .a2dp
    private var sampleRate: Double = 48_000
    private var outputRunning = false
    private var inputRunning = false
    private var events: [String] = []
    private var listeners: [@Sendable () -> Void] = []
    private var mainThreadCalls: [String] = []
    private var discoveryCount = 0
    private var allowed: Bool? = true
    private var shen = true
    private var exposeInputDevice = true

    var name = "Test AirPods Pro"
    var modelUID: String?
    var scoDelay: TimeInterval = 0.05
    var a2dpDelay: TimeInterval = 0.05
    var inputStopDelay: TimeInterval = 0.04
    var discoveryDelay: TimeInterval = 0
    var forcedLowStereoEngages = 0

    var recordedEvents: [String] { lock.withLock { events } }
    var btfoWrites: [UInt32] {
        recordedEvents.compactMap { $0 == "btfo=1" ? 1 : ($0 == "btfo=0" ? 0 : nil) }
    }
    var currentSampleRate: Double { lock.withLock { sampleRate } }
    var callsOnMainThread: [String] { lock.withLock { mainThreadCalls } }
    var discoveries: Int { lock.withLock { discoveryCount } }

    func record(_ event: String) {
        lock.withLock { events.append(event) }
    }

    var profileName: String {
        lock.withLock { BluetoothAudioProfile.fourCCString(profile.rawValue) }
    }

    func setOutputRunning(_ running: Bool) {
        lock.withLock { outputRunning = running }
        fireListeners()
    }

    func setStereoHFPAllowed(_ value: Bool?) {
        lock.withLock { allowed = value }
        fireListeners()
    }

    func setStereoHFPEnabledFlag(_ value: Bool) {
        lock.withLock { shen = value }
    }

    func setInputRunning(_ running: Bool) {
        lock.withLock { inputRunning = running }
    }

    func setInputDeviceAvailable(_ available: Bool) {
        lock.withLock { exposeInputDevice = available }
    }

    func stopInputSoon() {
        linkQueue.asyncAfter(deadline: .now() + inputStopDelay) { [self] in
            setInputRunning(false)
            fireListeners()
        }
    }

    func fireListeners() {
        let blocks = lock.withLock { listeners }
        for block in blocks { block() }
    }

    private func touch(_ name: String) {
        if Thread.isMainThread {
            lock.withLock { mainThreadCalls.append(name) }
        }
    }

    func allDevices() -> [AudioDeviceID] {
        touch("allDevices")
        return lock.withLock { exposeInputDevice ? [Self.outputID, Self.inputID] : [Self.outputID] }
    }
    func defaultOutputDeviceID() -> AudioDeviceID { touch("defaultOutputDeviceID"); return Self.outputID }
    func defaultInputDeviceID() -> AudioDeviceID {
        touch("defaultInputDeviceID")
        return lock.withLock { exposeInputDevice ? Self.inputID : 0 }
    }
    func isAlive(_ deviceID: AudioDeviceID) -> Bool { touch("isAlive"); return true }

    func isRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool {
        touch("isRunningSomewhere")
        return lock.withLock { deviceID == Self.outputID ? outputRunning : inputRunning }
    }

    func transportType(_ deviceID: AudioDeviceID) -> UInt32? { touch("transportType"); return kAudioDeviceTransportTypeBluetooth }
    func deviceName(_ deviceID: AudioDeviceID) -> String? { touch("deviceName"); return name }
    func deviceModelUID(_ deviceID: AudioDeviceID) -> String? { touch("deviceModelUID"); return modelUID }
    func deviceUID(_ deviceID: AudioDeviceID) -> String? {
        touch("deviceUID")
        return deviceID == Self.outputID ? "TEST:output" : "TEST:input"
    }
    func nominalSampleRate(_ deviceID: AudioDeviceID) -> Double { touch("nominalSampleRate"); return currentSampleRate }
    func streamCount(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        touch("streamCount")
        if scope == kAudioDevicePropertyScopeInput {
            return lock.withLock { exposeInputDevice ? 1 : 0 }
        }
        return 1
    }
    func relatedDevices(_ deviceID: AudioDeviceID) -> [AudioDeviceID] {
        touch("relatedDevices")
        return lock.withLock { exposeInputDevice ? [Self.inputID] : [] }
    }
    func stereoHFPSupported(_ deviceID: AudioDeviceID) -> Bool { touch("stereoHFPSupported"); return true }
    func stereoHFPAllowed(_ deviceID: AudioDeviceID) -> Bool? { touch("stereoHFPAllowed"); return lock.withLock { allowed } }
    func stereoHFPEnabled(_ deviceID: AudioDeviceID) -> Bool { touch("stereoHFPEnabled"); return lock.withLock { shen } }
    func isFormatSettable(_ deviceID: AudioDeviceID) -> Bool { touch("isFormatSettable"); return true }

    func currentAudioProfile(_ deviceID: AudioDeviceID) -> UInt32? {
        touch("currentAudioProfile")
        return lock.withLock { profile.rawValue }
    }

    @discardableResult
    func setBluetoothFormat(_ deviceID: AudioDeviceID, format: UInt32) -> OSStatus {
        touch("setBluetoothFormat")
        record("btfo=\(format)")
        if format == BluetoothAudioProperty.formatStereoHFP {
            let (alreadySCO, lowStereo): (Bool, Bool) = lock.withLock {
                if profile == .sco { return (true, false) }
                let forced = forcedLowStereoEngages > 0
                if forced { forcedLowStereoEngages -= 1 }
                return (false, outputRunning || forced)
            }
            if alreadySCO {
                record("btfo=1 ignored (already tsco)")
                return noErr
            }
            linkQueue.asyncAfter(deadline: .now() + scoDelay) { [self] in
                lock.withLock {
                    profile = .sco
                    sampleRate = lowStereo ? 24_000 : 48_000
                    events.append("avcp=tsco")
                }
                fireListeners()
            }
        } else {
            if lock.withLock({ inputRunning }) {
                record("btfo=0 ignored (input IO running)")
                return noErr
            }
            linkQueue.asyncAfter(deadline: .now() + a2dpDelay) { [self] in
                lock.withLock {
                    profile = .a2dp
                    sampleRate = 48_000
                    events.append("avcp=tacl")
                }
                fireListeners()
            }
        }
        return noErr
    }

    func getVirtualMainVolume(_ deviceID: AudioDeviceID) -> Float? { touch("getVirtualMainVolume"); return 0.5 }
    func hasSettableVirtualMainVolume(_ deviceID: AudioDeviceID) -> Bool { touch("hasSettableVirtualMainVolume"); return true }
    func hasSettableVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool { touch("hasSettableVolume"); return true }
    func getChannelVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Float? { touch("getChannelVolume"); return 0.5 }
    func setChannelVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement, volume: Float) -> OSStatus {
        touch("setChannelVolume")
        return noErr
    }
    func setVirtualMainVolume(_ deviceID: AudioDeviceID, volume: Float) -> OSStatus { touch("setVirtualMainVolume"); return noErr }

    func addPropertyListener(
        objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        queue: DispatchQueue,
        block: @escaping @Sendable () -> Void
    ) -> CoreAudioListenerToken? {
        touch("addPropertyListener")
        lock.withLock { listeners.append(block) }
        return nil
    }

    func discoverBluetoothHeadsets() -> [BluetoothHeadsetDevice] {
        touch("discoverBluetoothHeadsets")
        if discoveryDelay > 0 {
            Thread.sleep(forTimeInterval: discoveryDelay)
        }
        return lock.withLock {
            discoveryCount += 1
            return [BluetoothHeadsetDevice(
                outputDeviceID: Self.outputID,
                inputDeviceID: exposeInputDevice ? Self.inputID : nil,
                name: name,
                outputUID: "TEST:output",
                modelUID: modelUID,
                transportType: kAudioDeviceTransportTypeBluetooth,
                stereoHFPSupported: true,
                stereoHFPAllowed: allowed,
                stereoHFPEnabled: shen,
                formatSettable: true,
                currentProfileRaw: profile.rawValue,
                nominalSampleRate: sampleRate,
                isOutputRunning: outputRunning,
                isInputRunning: inputRunning,
                isDefaultOutput: true
            )]
        }
    }
}

final class RecordingInputKeeper: InputKeeperControlling, @unchecked Sendable {
    private let hardware: ScriptedHeadsetHardware
    private let lock = NSLock()
    private var holding = false
    private var deviceDiedHandler: (@Sendable (AudioDeviceID) -> Void)?

    var onDeviceDied: (@Sendable (AudioDeviceID) -> Void)? {
        get { lock.withLock { deviceDiedHandler } }
        set { lock.withLock { deviceDiedHandler = newValue } }
    }

    init(hardware: ScriptedHeadsetHardware) {
        self.hardware = hardware
    }

    var isHolding: Bool { lock.withLock { holding } }

    func startHolding(inputDeviceID: AudioDeviceID) -> Bool {
        if lock.withLock({ holding }) { return true }
        hardware.record("keeper.start(avcp=\(hardware.profileName))")
        hardware.setInputRunning(true)
        lock.withLock { holding = true }
        return true
    }

    func stopHolding() {
        let wasHolding = lock.withLock {
            let was = holding
            holding = false
            return was
        }
        guard wasHolding else { return }
        hardware.record("keeper.stop")
        hardware.stopInputSoon()
    }
}

final class FakeHIDLister: BluetoothHIDDeviceListing, @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String]?
    private var fetches = 0

    init(names: [String]? = []) {
        self.names = names
    }

    var fetchCount: Int { lock.withLock { fetches } }

    func connectedHIDDeviceNames() -> [String]? {
        lock.withLock {
            fetches += 1
            return names
        }
    }

    static func hid(_ names: String...) -> FakeHIDLister {
        FakeHIDLister(names: names)
    }
}

final class AirbandTestHarness: @unchecked Sendable {
    let hardware = ScriptedHeadsetHardware()
    let keeper: RecordingInputKeeper

    init() {
        self.keeper = RecordingInputKeeper(hardware: hardware)
    }
}

// MARK: - Volume & HAL Tests

final class AirbandVolumeAndHALTests: XCTestCase {
    func testFourCCSelectorsMatchBTAudioHALPlugin() {
        XCTAssertEqual(BluetoothAudioProfile.fourCCString(BluetoothAudioProperty.stereoHFPSupported), "shsp")
        XCTAssertEqual(BluetoothAudioProfile.fourCCString(BluetoothAudioProperty.stereoHFPEnabled), "shen")
        XCTAssertEqual(BluetoothAudioProfile.fourCCString(BluetoothAudioProperty.stereoHFPAllowed), "shal")
        XCTAssertEqual(BluetoothAudioProfile.fourCCString(BluetoothAudioProperty.format), "btfo")
        XCTAssertEqual(BluetoothAudioProfile.fourCCString(BluetoothAudioProperty.currentAudioProfile), "avcp")
        XCTAssertEqual(BluetoothAudioProfile.fourCCString(BluetoothAudioProfile.a2dp.rawValue), "tacl")
        XCTAssertEqual(BluetoothAudioProfile.fourCCString(BluetoothAudioProfile.sco.rawValue), "tsco")
    }

    func testDiscoveryCarriesModelUIDAndAirPodsMaxDetection() {
        let mock = MockBluetoothAudioHardware()
        mock.modelUID = "202d 4c"
        let found = mock.discoverBluetoothHeadsets()
        XCTAssertEqual(found.first?.modelUID, "202d 4c")
        XCTAssertEqual(found.first?.isAirPodsMax, true)
        XCTAssertEqual(found.first?.symbolName, "airpodsmax")
    }

    func testExplicitStereoChannelsPreferredToForceCenteredBalance() {
        let mock = MockBluetoothAudioHardware()
        mock.currentProfile = BluetoothAudioProfile.sco.rawValue
        mock.hasVirtualMainVolume = true
        mock.hasStereoChannels = true
        mock.channelVolumes = [1: 0.9, 2: 0.2]

        let ok = SystemAudioVolume.setOutputVolume(
            hardware: mock,
            deviceID: 100,
            volume: 0.45,
            expectedProfile: BluetoothAudioProfile.sco.rawValue
        )

        XCTAssertTrue(ok)
        XCTAssertEqual(mock.channelVolumes[1] ?? -1, 0.45, accuracy: 0.0001)
        XCTAssertEqual(mock.channelVolumes[2] ?? -1, 0.45, accuracy: 0.0001)
    }

    func testStereoBalanceRollbackWhenProfileFlipsMidWrite() {
        let mock = MockBluetoothAudioHardware()
        mock.currentProfile = BluetoothAudioProfile.sco.rawValue
        mock.channelVolumes = [1: 0.7, 2: 0.7]
        mock.flipProfileAfterLeftWriteTo = BluetoothAudioProfile.a2dp.rawValue

        let ok = SystemAudioVolume.setOutputVolume(
            hardware: mock,
            deviceID: 100,
            volume: 0.2,
            expectedProfile: BluetoothAudioProfile.sco.rawValue
        )

        XCTAssertFalse(ok)
        XCTAssertEqual(mock.currentProfile, BluetoothAudioProfile.a2dp.rawValue)
    }

    func testStereoBalanceRollbackWhenRightChannelWriteFails() {
        let mock = MockBluetoothAudioHardware()
        mock.currentProfile = BluetoothAudioProfile.sco.rawValue
        mock.channelVolumes = [1: 0.5, 2: 0.5]
        mock.failRightWriteWith = kAudioHardwareUnspecifiedError

        let ok = SystemAudioVolume.setOutputVolume(
            hardware: mock,
            deviceID: 100,
            volume: 0.9,
            expectedProfile: BluetoothAudioProfile.sco.rawValue
        )

        XCTAssertFalse(ok)
        XCTAssertEqual(mock.channelVolumes[1] ?? -1, 0.5, accuracy: 0.0001)
        XCTAssertEqual(mock.channelVolumes[2] ?? -1, 0.5, accuracy: 0.0001)
    }

    func testRebalanceEqualizesDriftedLeftAndRightChannels() {
        let mock = MockBluetoothAudioHardware()
        mock.currentProfile = BluetoothAudioProfile.sco.rawValue
        mock.channelVolumes = [1: 0.62, 2: 0.31]

        let fixed = SystemAudioVolume.rebalanceIfDrifted(
            hardware: mock,
            deviceID: 100,
            expectedProfile: BluetoothAudioProfile.sco.rawValue,
            preferredVolume: 0.62
        )

        XCTAssertTrue(fixed)
        XCTAssertEqual(mock.channelVolumes[1] ?? -1, 0.62, accuracy: 0.0001)
        XCTAssertEqual(mock.channelVolumes[2] ?? -1, 0.62, accuracy: 0.0001)
    }

    func testEntryClampsLoudAsymmetricBluetoothdSpikeThenFadesInCentered() {
        let mock = MockBluetoothAudioHardware()
        mock.currentProfile = BluetoothAudioProfile.a2dp.rawValue
        mock.channelVolumes = [1: 0.35, 2: 0.35]
        mock.virtualMainVolume = 0.35

        var fastConfig = StereoHFPTransitionConfig.default
        fastConfig.fadeOutDuration = 0.01
        fastConfig.fadeOutSteps = 2
        fastConfig.postFadeOutSettle = 0.005
        fastConfig.entryFadeInDuration = 0.02
        fastConfig.entryFadeInSteps = 4
        fastConfig.entrySettleDelay = 0.08
        fastConfig.volumeSyncInterval = 0.01
        fastConfig.volumeSyncTimeout = 0.5
        fastConfig.rebalanceCheckDelays = [0.02]

        let controller = StereoHFPVolumeController(hardware: mock, config: fastConfig)
        controller.prepareForEntry(outputDeviceID: 100)

        let (historyBeforeSpike, channelWritesBeforeSpike, virtualWritesBeforeSpike) = mock.lock.withLock {
            (mock.volumeHistory.count, mock.recordedChannelWrites.count, mock.recordedVirtualWrites.count)
        }
        mock.simulateBluetoothdLoudHFPVolumeSpike(left: 0.95, right: 0.50)

        waitUntil("entry fade completes centered at 0.35") {
            mock.lock.withLock {
                abs((mock.channelVolumes[1] ?? -1) - 0.35) < 0.01 && abs((mock.channelVolumes[2] ?? -1) - 0.35) < 0.01
            }
        }

        let afterSpike = mock.lock.withLock { Array(mock.volumeHistory[historyBeforeSpike...]) }
        XCTAssertTrue(afterSpike.contains { $0.0 <= 0.001 && $0.1 <= 0.001 })
        let written = mock.lock.withLock {
            mock.recordedChannelWrites[channelWritesBeforeSpike...].map(\.1) + mock.recordedVirtualWrites[virtualWritesBeforeSpike...]
        }
        XCTAssertLessThanOrEqual(written.max() ?? 0, 0.351)

        mock.lock.withLock {
            mock.channelVolumes = [1: 0.50, 2: 0.50]
            mock.virtualMainVolume = 0.50
        }

        let exitDone = expectation(description: "exit release completes")
        controller.fadeOutAndRelease(
            outputDeviceID: 100,
            releaseAction: {
                mock.setBluetoothFormat(100, format: BluetoothAudioProperty.formatA2DP)
                mock.lock.withLock {
                    mock.channelVolumes = [1: 0.35, 2: 0.35]
                    mock.virtualMainVolume = 0.35
                    mock.currentProfile = BluetoothAudioProfile.a2dp.rawValue
                }
            },
            completion: {
                exitDone.fulfill()
            }
        )
        wait(for: [exitDone], timeout: 1.0)

        waitUntil("HFP volume synced back to A2DP") {
            mock.lock.withLock {
                abs((mock.channelVolumes[1] ?? -1) - 0.50) < 0.01 && abs((mock.channelVolumes[2] ?? -1) - 0.50) < 0.01
            }
        }

        XCTAssertEqual(mock.recordedBtfoWrites, [0])
        XCTAssertEqual(mock.channelVolumes[1] ?? -1, 0.50, accuracy: 0.01)
        XCTAssertEqual(mock.channelVolumes[2] ?? -1, 0.50, accuracy: 0.01)
    }

    private static var idleEntryConfig: StereoHFPTransitionConfig {
        var config = StereoHFPTransitionConfig.default
        config.fadeOutDuration = 0.01
        config.fadeOutSteps = 2
        config.fadeOutMaxDuration = 0.05
        config.postFadeOutSettle = 0
        config.entrySettleDelay = 0.08
        config.volumeSyncInterval = 0.01
        config.volumeSyncTimeout = 1.0
        config.rebalanceCheckDelays = [0.02]
        config.idleEntryReassertDelays = [0.05, 0.25, 0.45]
        config.idleEntrySpikeWindow = 0.10
        return config
    }

    func testIdleReenableAfterFadeOutRestoresSavedVolumeCentered() {
        let mock = MockBluetoothAudioHardware()
        mock.currentProfile = BluetoothAudioProfile.a2dp.rawValue
        mock.running = false
        mock.channelVolumes = [1: 0.45, 2: 0.45]
        mock.virtualMainVolume = 0.45
        let controller = StereoHFPVolumeController(hardware: mock, config: Self.idleEntryConfig)

        controller.prepareForEntry(outputDeviceID: 100)
        mock.simulateBluetoothdLoudHFPVolumeSpike(left: 0.45, right: 0.45)
        waitUntil("first idle entry finishes") { !controller.isIdleEntryRestorePending }

        mock.lock.withLock { mock.running = true }
        let plan = controller.fadeOutForRelease(outputDeviceID: 100)
        XCTAssertNil(plan.manualHFPVolume)
        XCTAssertEqual(mock.levels().left, 0, accuracy: 0.0001)
        XCTAssertEqual(mock.levels().right, 0, accuracy: 0.0001)
        mock.lock.withLock {
            mock.recordedBtfoWrites.append(0)
            mock.currentProfile = BluetoothAudioProfile.a2dp.rawValue
        }
        controller.completeRelease(outputDeviceID: 100, plan: plan)

        mock.lock.withLock { mock.running = false }
        controller.prepareForEntry(outputDeviceID: 100)
        XCTAssertTrue(controller.isIdleEntryRestorePending)
        let writesStart = mock.lock.withLock { mock.recordedChannelWrites.count }

        mock.simulateBluetoothdLoudHFPVolumeSpike(left: 0.05, right: 0.05)
        controller.applySavedVolumeForIdleEntry(outputDeviceID: 100)
        waitUntil("saved volume restored on tsco") {
            let (l, r) = mock.levels()
            return abs(l - 0.45) < 0.001 && abs(r - 0.45) < 0.001
        }

        Thread.sleep(forTimeInterval: 0.15)
        mock.simulateVolumeChange(left: 0.05, right: 0.05)
        waitUntil("idle entry restore finishes") { !controller.isIdleEntryRestorePending }

        let (left, right) = mock.levels()
        XCTAssertEqual(left, 0.45, accuracy: 0.001)
        XCTAssertEqual(right, 0.45, accuracy: 0.001)
        let writes = mock.lock.withLock { Array(mock.recordedChannelWrites[writesStart...]) }
        XCTAssertFalse(writes.isEmpty)
        XCTAssertEqual(writes.count % 2, 0)
        for pair in stride(from: 0, to: writes.count - 1, by: 2) {
            XCTAssertEqual(writes[pair].0, 1)
            XCTAssertEqual(writes[pair + 1].0, 2)
            XCTAssertEqual(writes[pair].1, writes[pair + 1].1)
        }
        XCTAssertLessThanOrEqual(writes.map(\.1).max() ?? 0, 0.451)
    }

    func testIdleEntryRestoreCentersLopsidedBluetoothdPush() {
        let mock = MockBluetoothAudioHardware()
        mock.running = false
        mock.channelVolumes = [1: 0.3, 2: 0.3]
        mock.virtualMainVolume = 0.3
        let controller = StereoHFPVolumeController(hardware: mock, config: Self.idleEntryConfig)

        controller.prepareForEntry(outputDeviceID: 100)
        mock.simulateBluetoothdLoudHFPVolumeSpike(left: 0.0, right: 0.04)
        waitUntil("idle entry restore finishes") { !controller.isIdleEntryRestorePending }

        let (left, right) = mock.levels()
        XCTAssertEqual(left, 0.3, accuracy: 0.001)
        XCTAssertEqual(right, 0.3, accuracy: 0.001)
    }

    func testIdleEntryStopsReassertingAfterManualVolumeChange() {
        let mock = MockBluetoothAudioHardware()
        mock.running = false
        mock.channelVolumes = [1: 0.4, 2: 0.4]
        mock.virtualMainVolume = 0.4
        let controller = StereoHFPVolumeController(hardware: mock, config: Self.idleEntryConfig)

        controller.prepareForEntry(outputDeviceID: 100)
        mock.simulateBluetoothdLoudHFPVolumeSpike(left: 0.02, right: 0.02)
        waitUntil("restored") { abs(mock.levels().left - 0.4) < 0.001 }

        Thread.sleep(forTimeInterval: 0.15)
        mock.simulateVolumeChange(left: 0.7, right: 0.7)
        waitUntil("idle entry restore finishes") { !controller.isIdleEntryRestorePending }

        XCTAssertEqual(mock.levels().left, 0.7, accuracy: 0.001)
        XCTAssertEqual(mock.levels().right, 0.7, accuracy: 0.001)
    }

    func testStereoHFPReleaseDoesNotSyncMediaAttenuatedVolumeToA2DP() {
        let mock = MockBluetoothAudioHardware()
        mock.currentProfile = BluetoothAudioProfile.a2dp.rawValue
        mock.running = false
        mock.channelVolumes = [1: 0.60, 2: 0.60]
        mock.virtualMainVolume = 0.60
        let arbiter = OutputVolumeArbiter(hardware: mock)
        let controller = StereoHFPVolumeController(hardware: mock, config: Self.idleEntryConfig, arbiter: arbiter)

        controller.prepareForEntry(outputDeviceID: 100)
        mock.simulateBluetoothdLoudHFPVolumeSpike(left: 0.60, right: 0.60)
        waitUntil("idle entry restore settles") { !controller.isIdleEntryRestorePending }

        // MediaPlaybackController starts attenuating output volume while in SCO.
        let lease = arbiter.beginMediaAttenuation(
            domain: OutputVolumeDomain(deviceID: 100, profile: BluetoothAudioProfile.sco.rawValue),
            baseVolume: 0.60
        )
        _ = arbiter.writeMediaVolume(token: lease.token, domain: lease.domain, volume: 0.10)

        let plan = controller.fadeOutForRelease(outputDeviceID: 100)
        XCTAssertNil(plan.manualHFPVolume, "Active media attenuation must never be synced back to A2DP")

        mock.lock.withLock {
            mock.currentProfile = BluetoothAudioProfile.a2dp.rawValue
            mock.channelVolumes = [1: 0.60, 2: 0.60]
            mock.virtualMainVolume = 0.60
        }
        controller.completeRelease(outputDeviceID: 100, plan: plan)
        Thread.sleep(forTimeInterval: 0.08)

        XCTAssertEqual(mock.levels().left, 0.60, accuracy: 0.001)
        XCTAssertEqual(mock.levels().right, 0.60, accuracy: 0.001)
        arbiter.releaseMediaAttenuation(token: lease.token)
    }

    func testStereoHFPReleaseNeverSyncsNearZeroVolumeToA2DP() {
        let mock = MockBluetoothAudioHardware()
        mock.currentProfile = BluetoothAudioProfile.a2dp.rawValue
        mock.running = false
        mock.channelVolumes = [1: 0.55, 2: 0.55]
        mock.virtualMainVolume = 0.55
        let arbiter = OutputVolumeArbiter(hardware: mock)
        let controller = StereoHFPVolumeController(hardware: mock, config: Self.idleEntryConfig, arbiter: arbiter)

        controller.prepareForEntry(outputDeviceID: 100)
        mock.simulateBluetoothdLoudHFPVolumeSpike(left: 0.55, right: 0.55)
        waitUntil("idle entry restore settles") { !controller.isIdleEntryRestorePending }

        // Simulate stale near-zero HFP readback (< minimumRestorableVolume) without a media lease.
        mock.lock.withLock {
            mock.channelVolumes = [1: 0.0, 2: 0.0]
            mock.virtualMainVolume = 0.0
        }
        let plan = controller.fadeOutForRelease(outputDeviceID: 100)
        XCTAssertNil(plan.manualHFPVolume, "Near-zero HFP volume must never be synced to A2DP")

        mock.lock.withLock {
            mock.currentProfile = BluetoothAudioProfile.a2dp.rawValue
            mock.channelVolumes = [1: 0.55, 2: 0.55]
            mock.virtualMainVolume = 0.55
        }
        controller.completeRelease(outputDeviceID: 100, plan: plan)
        Thread.sleep(forTimeInterval: 0.08)

        XCTAssertEqual(mock.levels().left, 0.55, accuracy: 0.001)
        XCTAssertEqual(mock.levels().right, 0.55, accuracy: 0.001)
    }

    func testStereoHFPEntrySnapshotsArbiterBaseVolumeDuringActiveMediaFade() {
        let mock = MockBluetoothAudioHardware()
        mock.currentProfile = BluetoothAudioProfile.a2dp.rawValue
        mock.running = false
        mock.channelVolumes = [1: 0.08, 2: 0.08]
        mock.virtualMainVolume = 0.08
        let arbiter = OutputVolumeArbiter(hardware: mock)
        let lease = arbiter.beginMediaAttenuation(
            domain: OutputVolumeDomain(deviceID: 100, profile: BluetoothAudioProfile.a2dp.rawValue),
            baseVolume: 0.65
        )

        let controller = StereoHFPVolumeController(hardware: mock, config: Self.idleEntryConfig, arbiter: arbiter)
        controller.prepareForEntry(outputDeviceID: 100)
        mock.simulateBluetoothdLoudHFPVolumeSpike(left: 0.02, right: 0.02)
        waitUntil("idle entry restores arbiter baseVolume") { !controller.isIdleEntryRestorePending }

        XCTAssertEqual(mock.levels().left, 0.65, accuracy: 0.001)
        XCTAssertEqual(mock.levels().right, 0.65, accuracy: 0.001)
        arbiter.releaseMediaAttenuation(token: lease.token)
    }
}

// MARK: - Transition & Controller Tests

@MainActor
final class HighStereoTransitionTests: XCTestCase {
    private let harness = AirbandTestHarness()
    private var hardware: ScriptedHeadsetHardware { harness.hardware }
    private var keeper: RecordingInputKeeper { harness.keeper }

    private static var fastVolumeConfig: StereoHFPTransitionConfig {
        var config = StereoHFPTransitionConfig.default
        config.fadeOutDuration = 0.01
        config.fadeOutSteps = 2
        config.fadeOutMaxDuration = 0.02
        config.postFadeOutSettle = 0
        config.entryFadeInDuration = 0.01
        config.entryFadeInSteps = 2
        config.entrySettleDelay = 0.05
        config.volumeSyncInterval = 0.01
        config.volumeSyncTimeout = 0.1
        config.rebalanceCheckDelays = []
        return config
    }

    private static var timing: HighStereoTimingConfig {
        var timing = HighStereoTimingConfig.default
        timing.audioPauseRecheckDelay = 0.03
        timing.postEngageRefreshDelays = []
        timing.postRecordingRecoveryDelay = 0.05
        return timing
    }

    private func makeController(
        autoEnable: Bool = false,
        hidLister: BluetoothHIDDeviceListing = FakeHIDLister(),
        hidRefreshInterval: TimeInterval = 15
    ) -> AirbandController {
        var settings = AppSettings.default
        settings.airbandEnabled = false
        settings.airbandAutoEnableOnConnect = autoEnable
        settings.airbandPrewarmMic = true

        let controller = AirbandController(
            hardware: hardware,
            inputKeeper: keeper,
            timing: Self.timing,
            volumeConfig: Self.fastVolumeConfig,
            micAuthorization: { .authorized },
            integratesWithSystem: false,
            startMonitoring: true,
            hidLister: hidLister,
            hidRefreshInterval: hidRefreshInterval,
            initialSettings: settings
        )
        waitUntil("first device scan") { controller.selectedHeadset != nil }
        return controller
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func index(of event: String, in events: [String], after start: Int = 0) -> Int? {
        events.indices.dropFirst(start).first { events[$0] == event }
    }

    func testEngagingWhileAudioPlaysWaitsForPauseThenEngages48k() {
        hardware.setOutputRunning(true)
        let controller = makeController()

        controller.isEnabled = true
        XCTAssertEqual(controller.state, .pendingAudioPause)

        hardware.fireListeners()
        spin(0.3)
        XCTAssertEqual(controller.state, .pendingAudioPause)
        XCTAssertEqual(hardware.btfoWrites, [])

        hardware.setOutputRunning(false)
        waitUntil("auto-engages once playback pauses") { controller.state == .activeHighStereo }
        XCTAssertEqual(hardware.btfoWrites, [1])
        XCTAssertEqual(hardware.currentSampleRate, 48_000)
        XCTAssertEqual(hardware.callsOnMainThread, [])
    }

    func testAirPodsMax2WaitsForOutputIdleThenEngages48k() {
        hardware.name = "Shawn’s AirPods Max 2"
        hardware.modelUID = "202d 4c"
        hardware.setStereoHFPEnabledFlag(true)
        hardware.setOutputRunning(true)
        let controller = makeController()
        XCTAssertEqual(controller.selectedHeadset?.isAirPodsMax, true)
        XCTAssertEqual(controller.selectedHeadset?.canUseStereoHFP, true)

        controller.isEnabled = true
        XCTAssertEqual(controller.state, .pendingAudioPause)
        XCTAssertEqual(hardware.btfoWrites, [])

        hardware.setOutputRunning(false)
        waitUntil("engages once output IO stops") { controller.state == .activeHighStereo }
        XCTAssertEqual(hardware.btfoWrites, [1])
        XCTAssertEqual(hardware.currentSampleRate, 48_000)
        XCTAssertEqual(hardware.callsOnMainThread, [])
    }

    func testEngineRechecksOutputIOOnHardwareQueueBeforeBtfo() {
        let volume = StereoHFPVolumeController(hardware: hardware, config: Self.fastVolumeConfig)
        let engine = HighStereoTransitionEngine(
            hardware: hardware,
            keeper: keeper,
            volume: volume,
            timing: Self.timing,
            queue: DispatchQueue(label: "test.engine")
        )
        hardware.setOutputRunning(true)
        engine.noteRequest(generation: 1)

        let done = expectation(description: "engage outcome")
        engine.engage(
            outputID: ScriptedHeadsetHardware.outputID,
            inputID: ScriptedHeadsetHardware.inputID,
            holdInput: true,
            generation: 1
        ) { outcome in
            XCTAssertEqual(outcome, .outputBusy)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(hardware.btfoWrites, [])
        XCTAssertFalse(keeper.isHolding)
    }

    func testRapidOffOnCompletesReleaseAndWaitsForA2DPBeforeReengaging() {
        hardware.a2dpDelay = 0.15
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("first engage") { controller.state == .activeHighStereo && controller.isKeeperHolding }

        controller.isEnabled = false
        XCTAssertEqual(controller.state, .disabling)
        controller.isEnabled = true

        waitUntil("re-engaged at 48 kHz", timeout: 5) {
            controller.state == .activeHighStereo && controller.isKeeperHolding && self.hardware.btfoWrites == [1, 0, 1]
        }

        let events = hardware.recordedEvents
        XCTAssertFalse(events.contains { $0.contains("ignored") })
        guard let firstStart = index(of: "keeper.start(avcp=tsco)", in: events),
              let stop = index(of: "keeper.stop", in: events, after: firstStart),
              let release = index(of: "btfo=0", in: events, after: stop),
              let backToA2DP = index(of: "avcp=tacl", in: events, after: release),
              let reengage = index(of: "btfo=1", in: events, after: backToA2DP),
              let secondStart = index(of: "keeper.start(avcp=tsco)", in: events, after: reengage)
        else {
            return XCTFail("Unexpected transition order: \(events)")
        }
        XCTAssertLessThan(stop, release)
        XCTAssertLessThan(backToA2DP, reengage)
        XCTAssertLessThan(reengage, secondStart)
        XCTAssertEqual(hardware.callsOnMainThread, [])
    }

    func testDisableShowsDisablingUntilReleaseFinishes() {
        hardware.a2dpDelay = 0.2
        let controller = makeController()

        controller.isEnabled = true
        XCTAssertEqual(controller.state, .enabling)
        XCTAssertTrue(controller.state.isTransitioning)
        waitUntil("engaged") { controller.state == .activeHighStereo }
        XCTAssertFalse(controller.state.isTransitioning)

        controller.isEnabled = false
        XCTAssertEqual(controller.state, .disabling)
        XCTAssertTrue(controller.state.isTransitioning)
        XCTAssertFalse(controller.state.isActivelyEngaged)

        waitUntil("release finished") { controller.state == .off }
        XCTAssertEqual(hardware.btfoWrites, [1, 0])
        XCTAssertEqual(hardware.profileName, "tacl")
        XCTAssertFalse(controller.state.isTransitioning)
    }

    func testInputKeeperStartsOnlyAfterProfileReachesSCO() {
        hardware.scoDelay = 0.25
        let controller = makeController()

        controller.isEnabled = true
        XCTAssertEqual(controller.state, .enabling)
        waitUntil("keeper holding") { controller.isKeeperHolding }

        let events = hardware.recordedEvents
        guard let btfo = index(of: "btfo=1", in: events),
              let sco = index(of: "avcp=tsco", in: events),
              let start = events.firstIndex(where: { $0.hasPrefix("keeper.start") })
        else {
            return XCTFail("Unexpected transition order: \(events)")
        }
        XCTAssertLessThan(btfo, sco)
        XCTAssertLessThan(sco, start)
        XCTAssertEqual(events[start], "keeper.start(avcp=tsco)")
        waitUntil("reports High Stereo") { controller.state == .activeHighStereo }
    }

    func testLandingInLowStereoRecoversOnceWhenOutputIsIdle() {
        hardware.forcedLowStereoEngages = 1
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("recovered to 48 kHz", timeout: 5) {
            controller.state == .activeHighStereo && self.hardware.btfoWrites == [1, 0, 1]
        }
        XCTAssertEqual(hardware.currentSampleRate, 48_000)
        XCTAssertFalse(hardware.recordedEvents.contains { $0.contains("ignored") })
    }

    func testLowStereoRecoveryRunsAtMostOncePerEnable() {
        hardware.forcedLowStereoEngages = 2
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("settles in Low Stereo after one recovery", timeout: 5) {
            controller.state == .activeLowOrDegraded(sampleRate: 24_000) && self.hardware.btfoWrites == [1, 0, 1]
        }
        hardware.fireListeners()
        spin(0.5)
        XCTAssertEqual(hardware.btfoWrites, [1, 0, 1])
    }

    func testListenerStormCoalescesIntoFewScansOffMainThread() {
        hardware.discoveryDelay = 0.05
        let controller = makeController()
        let before = hardware.discoveries

        for _ in 0..<50 {
            hardware.fireListeners()
            controller.refreshDevices()
        }
        spin(0.4)

        XCTAssertLessThanOrEqual(hardware.discoveries - before, 2)
        XCTAssertEqual(hardware.callsOnMainThread, [])
    }

    func testShutdownReleasesSynchronously() {
        let controller = makeController()
        controller.isEnabled = true
        waitUntil("engaged") { controller.state == .activeHighStereo && controller.isKeeperHolding }

        controller.shutdownForTermination()

        let events = hardware.recordedEvents
        XCTAssertEqual(hardware.btfoWrites, [1, 0])
        XCTAssertFalse(keeper.isHolding)
        XCTAssertFalse(events.contains { $0.contains("ignored") })
    }

    func testAutoEnableOnConnectEngagesAndNotifiesCallback() {
        var callbackCount = 0
        var settings = AppSettings.default
        settings.airbandEnabled = false
        settings.airbandAutoEnableOnConnect = true
        settings.airbandPrewarmMic = true

        let controller = AirbandController(
            hardware: hardware,
            inputKeeper: keeper,
            timing: Self.timing,
            volumeConfig: Self.fastVolumeConfig,
            micAuthorization: { .authorized },
            integratesWithSystem: false,
            startMonitoring: true,
            hidLister: FakeHIDLister(),
            initialSettings: settings
        )
        controller.onAutoEnabled = {
            callbackCount += 1
        }

        waitUntil("auto-enabled and engaged") {
            controller.isEnabled && controller.state == .activeHighStereo && controller.isKeeperHolding
        }
        XCTAssertEqual(callbackCount, 1)
        XCTAssertEqual(controller.menuBarBadgeText, "48k")
    }

    func testRecordingSessionKeepsKeeperAliveAndSuppressesNewStarts() async throws {
        var settings = AppSettings.default
        settings.airbandEnabled = false
        settings.airbandAutoEnableOnConnect = false
        settings.airbandPrewarmMic = true

        let controller = AirbandController(
            hardware: hardware,
            inputKeeper: keeper,
            timing: Self.timing,
            volumeConfig: Self.fastVolumeConfig,
            micAuthorization: { .authorized },
            integratesWithSystem: false,
            startMonitoring: true,
            hidLister: FakeHIDLister(),
            initialSettings: settings
        )
        try await waitUntilAsync("first device scan") { controller.selectedHeadset != nil }

        controller.isEnabled = true
        try await waitUntilAsync("engaged with keeper holding") {
            controller.state == .activeHighStereo && controller.isKeeperHolding && self.keeper.isHolding
        }
        let eventsBeforeRecording = hardware.recordedEvents

        controller.beginRecordingSession()
        XCTAssertTrue(keeper.isHolding, "Active standby keeper must remain open during recording")
        XCTAssertTrue(controller.isKeeperHolding)
        XCTAssertEqual(controller.state, .activeHighStereo)
        XCTAssertEqual(hardware.btfoWrites, [1])

        // Listener storms while recording must neither stop keeper nor trigger btfo cycling.
        hardware.fireListeners()
        controller.refreshDevices()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(keeper.isHolding)
        XCTAssertEqual(hardware.btfoWrites, [1])
        XCTAssertEqual(hardware.recordedEvents, eventsBeforeRecording, "Keeper must not stop or restart during recording")

        controller.endRecordingSession()
        XCTAssertTrue(keeper.isHolding)
        XCTAssertEqual(hardware.btfoWrites, [1])

        // If keeper was NOT holding yet (e.g., prewarm toggled on mid-recording), starting is deferred
        // until endRecordingSession() so fallback AVAudioEngine capture sees no mid-session contention.
        controller.prewarmMic = false
        try await waitUntilAsync("keeper released after disabling prewarm") { !self.keeper.isHolding }

        controller.beginRecordingSession()
        controller.prewarmMic = true
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(keeper.isHolding, "Deferred keeper start must wait until recording finishes")

        controller.endRecordingSession()
        try await waitUntilAsync("deferred keeper starts once recording ends") {
            controller.isKeeperHolding && self.keeper.isHolding
        }
        XCTAssertEqual(hardware.btfoWrites, [1])
        controller.shutdownForTermination()
    }

    func testLateAppearingInputDeviceStartsInputKeeperAfterEngageWithZeroInput() async throws {
        hardware.setInputDeviceAvailable(false)

        var settings = AppSettings.default
        settings.airbandEnabled = false
        settings.airbandAutoEnableOnConnect = false
        settings.airbandPrewarmMic = true

        let controller = AirbandController(
            hardware: hardware,
            inputKeeper: keeper,
            timing: Self.timing,
            volumeConfig: Self.fastVolumeConfig,
            micAuthorization: { .authorized },
            integratesWithSystem: false,
            startMonitoring: true,
            hidLister: FakeHIDLister(),
            initialSettings: settings
        )
        try await waitUntilAsync("first device scan without input") { controller.selectedHeadset != nil }
        XCTAssertNil(controller.selectedHeadset?.inputDeviceID)

        controller.isEnabled = true
        try await waitUntilAsync("engaged in High Stereo without keeper") {
            controller.state == .activeHighStereo
                && self.hardware.btfoWrites == [1]
                && !controller.isKeeperHolding
                && !self.keeper.isHolding
        }

        hardware.setInputDeviceAvailable(true)
        hardware.fireListeners()

        try await waitUntilAsync("late input device starts InputKeeper") {
            controller.isKeeperHolding && self.keeper.isHolding
        }
        XCTAssertEqual(hardware.btfoWrites, [1])
        controller.shutdownForTermination()
    }

    func testEndRecordingSessionDebouncesKeeperAndLowStereoRecoveryAndCancelsOnNextBeginRecording() async throws {
        var timing = Self.timing
        timing.postRecordingRecoveryDelay = 0.25

        var settings = AppSettings.default
        settings.airbandEnabled = false
        settings.airbandAutoEnableOnConnect = false
        settings.airbandPrewarmMic = false

        let controller = AirbandController(
            hardware: hardware,
            inputKeeper: keeper,
            timing: timing,
            volumeConfig: Self.fastVolumeConfig,
            micAuthorization: { .authorized },
            integratesWithSystem: false,
            startMonitoring: true,
            hidLister: FakeHIDLister(),
            initialSettings: settings
        )
        try await waitUntilAsync("first device scan") { controller.selectedHeadset != nil }

        controller.isEnabled = true
        try await waitUntilAsync("engaged without keeper") {
            controller.state == .activeHighStereo && !self.keeper.isHolding
        }

        // Toggle prewarm during recording and verify endRecordingSession debounces keeper start.
        controller.beginRecordingSession()
        controller.prewarmMic = true
        controller.endRecordingSession()

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(keeper.isHolding, "Post-recording recovery must stay debounced inside the cooldown window")

        // Starting another recording inside the debounce window cancels pending keeper/btfo recovery.
        controller.beginRecordingSession()
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertFalse(keeper.isHolding, "Pending recovery must remain cancelled while next recording is active")

        // After the next recording ends without interruption, recovery executes once debounce elapses.
        controller.endRecordingSession()
        try await waitUntilAsync("keeper starts after debounce expires") {
            controller.isKeeperHolding && self.keeper.isHolding
        }
        controller.shutdownForTermination()
    }

    func testPrepareForFallbackCaptureStopsKeeperAndDrainsHardwareQueue() async throws {
        var settings = AppSettings.default
        settings.airbandEnabled = false
        settings.airbandAutoEnableOnConnect = false
        settings.airbandPrewarmMic = true

        let controller = AirbandController(
            hardware: hardware,
            inputKeeper: keeper,
            timing: Self.timing,
            volumeConfig: Self.fastVolumeConfig,
            micAuthorization: { .authorized },
            integratesWithSystem: false,
            startMonitoring: true,
            hidLister: FakeHIDLister(),
            initialSettings: settings
        )
        try await waitUntilAsync("first device scan") { controller.selectedHeadset != nil }

        controller.isEnabled = true
        try await waitUntilAsync("engaged with keeper holding") {
            controller.state == .activeHighStereo && controller.isKeeperHolding && self.keeper.isHolding
        }

        await controller.prepareForFallbackCapture()

        XCTAssertFalse(controller.isKeeperHolding)
        XCTAssertFalse(keeper.isHolding)
        XCTAssertTrue(hardware.recordedEvents.contains("keeper.stop"))
        controller.shutdownForTermination()
    }

    @MainActor
    private func waitUntilAsync(
        _ description: String,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting: \(description)", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

// MARK: - Bluetooth HID Blocking Tests

final class BluetoothHeadsetFlagTests: XCTestCase {
    private func headset(
        name: String = "AirPods Pro 3",
        modelUID: String? = nil,
        shsp: Bool,
        shal: Bool?,
        shen: Bool,
        btfo: Bool = true,
        isDefault: Bool = false
    ) -> BluetoothHeadsetDevice {
        BluetoothHeadsetDevice(
            outputDeviceID: 1,
            inputDeviceID: 2,
            name: name,
            outputUID: "\(name):output",
            modelUID: modelUID,
            transportType: kAudioDeviceTransportTypeBluetooth,
            stereoHFPSupported: shsp,
            stereoHFPAllowed: shal,
            stereoHFPEnabled: shen,
            formatSettable: btfo,
            currentProfileRaw: BluetoothAudioProfile.a2dp.rawValue,
            nominalSampleRate: 48_000,
            isOutputRunning: false,
            isInputRunning: false,
            isDefaultOutput: isDefault
        )
    }

    func testHIDBlockedHeadsetIsNotReportedAsUnsupported() {
        let d = headset(shsp: true, shal: false, shen: false)
        XCTAssertTrue(d.isBlockedByHID)
        XCTAssertFalse(d.canUseStereoHFP)
    }

    func testShenZeroDoesNotBlockWhenAllowed() {
        let d = headset(shsp: true, shal: true, shen: false)
        XCTAssertFalse(d.isBlockedByHID)
        XCTAssertTrue(d.canUseStereoHFP)
    }

    func testAirPodsMax2FlagsAreUsable() {
        let d = headset(name: "Shawn’s AirPods Max 2", modelUID: "202d 4c", shsp: true, shal: true, shen: true)
        XCTAssertTrue(d.canUseStereoHFP)
        XCTAssertFalse(d.isBlockedByHID)
        XCTAssertTrue(d.isAirPodsMax)
    }

    func testDiscoveryOrderPutsUsableThenHIDBlockedThenUnsupported() {
        let unsupportedDefault = headset(name: "Beats", shsp: false, shal: nil, shen: false, isDefault: true)
        let blocked = headset(name: "AirPods Max", shsp: true, shal: false, shen: false)
        let usableB = headset(name: "B AirPods", shsp: true, shal: true, shen: false)
        let usableADefault = headset(name: "Z AirPods", shsp: true, shal: true, shen: true, isDefault: true)
        let usableA = headset(name: "A AirPods", shsp: true, shal: true, shen: false)

        let sorted = [unsupportedDefault, blocked, usableB, usableADefault, usableA]
            .sorted(by: BluetoothHeadsetDevice.discoveryOrder)
        XCTAssertEqual(sorted.map(\.name), ["Z AirPods", "A AirPods", "B AirPods", "AirPods Max", "Beats"])
    }
}

final class BluetoothHIDRecordTests: XCTestCase {
    private func record(_ product: String?, _ transport: String?, page: Int?, usage: Int?) -> HIDDeviceRecord {
        HIDDeviceRecord(product: product, transport: transport, primaryUsagePage: page, primaryUsage: usage)
    }

    func testKeepsConnectedBluetoothInputDevicesDedupedInOrder() {
        let records = [
            record("Magic Keyboard", "Bluetooth", page: 1, usage: 6),
            record("Magic Keyboard", "Bluetooth", page: 12, usage: 1),
            record("Magic Keyboard", "Bluetooth", page: 1, usage: 6),
            record("MX Master 3S", "BluetoothLowEnergy", page: 1, usage: 2),
            record("Magic Trackpad", "Bluetooth", page: 13, usage: 5),
            record("Xbox Wireless Controller", "BluetoothLowEnergy", page: 1, usage: 5),
            record("Apple Internal Keyboard", "SPI", page: 1, usage: 6),
            record("USB Keyboard", "USB", page: 1, usage: 6),
        ]
        XCTAssertEqual(BluetoothHID.connectedDeviceNames(from: records), [
            "Magic Keyboard",
            "MX Master 3S",
            "Magic Trackpad",
            "Xbox Wireless Controller"
        ])
    }

    func testRealRegistryLookupSucceeds() {
        XCTAssertNotNil(IORegistryBluetoothHIDLister().connectedHIDDeviceNames())
    }
}

@MainActor
final class BluetoothHIDControllerTests: XCTestCase {
    private let harness = AirbandTestHarness()
    private var hardware: ScriptedHeadsetHardware { harness.hardware }
    private var keeper: RecordingInputKeeper { harness.keeper }

    private func makeController(
        hidLister: FakeHIDLister,
        hidRefreshInterval: TimeInterval = 60
    ) -> AirbandController {
        var volume = StereoHFPTransitionConfig.default
        volume.fadeOutDuration = 0.01
        volume.fadeOutSteps = 2
        volume.fadeOutMaxDuration = 0.02
        volume.postFadeOutSettle = 0
        volume.entryFadeInDuration = 0.01
        volume.entryFadeInSteps = 2
        volume.entrySettleDelay = 0.05
        volume.volumeSyncInterval = 0.01
        volume.volumeSyncTimeout = 0.1
        volume.rebalanceCheckDelays = []

        var timing = HighStereoTimingConfig.default
        timing.audioPauseRecheckDelay = 0.03
        timing.postEngageRefreshDelays = []

        var settings = AppSettings.default
        settings.airbandEnabled = false
        settings.airbandAutoEnableOnConnect = false

        let controller = AirbandController(
            hardware: hardware,
            inputKeeper: keeper,
            timing: timing,
            volumeConfig: volume,
            micAuthorization: { .authorized },
            integratesWithSystem: false,
            startMonitoring: true,
            hidLister: hidLister,
            hidRefreshInterval: hidRefreshInterval,
            initialSettings: settings
        )
        waitUntil("first device scan") { controller.selectedHeadset != nil }
        return controller
    }

    func testBlockedByHIDThenRecoversAutomaticallyWhenShalReturns() {
        hardware.setStereoHFPAllowed(false)
        hardware.setStereoHFPEnabledFlag(false)
        let lister = FakeHIDLister.hid("Magic Keyboard")
        let controller = makeController(hidLister: lister)

        controller.isEnabled = true
        waitUntil("reports HID block with device names") {
            controller.state == .blockedByBluetoothHID(devices: ["Magic Keyboard"])
        }
        XCTAssertEqual(controller.connectedHIDDevices, ["Magic Keyboard"])
        XCTAssertEqual(hardware.btfoWrites, [])

        hardware.setStereoHFPAllowed(true)
        waitUntil("re-engages at 48 kHz") { controller.state == .activeHighStereo }
        XCTAssertEqual(hardware.btfoWrites, [1])
        XCTAssertEqual(controller.connectedHIDDevices, [])
        XCTAssertEqual(hardware.callsOnMainThread, [])
    }

    func testKeyboardConnectingWhileEngagedReleasesThenReengages() {
        let lister = FakeHIDLister.hid("MX Keys")
        let controller = makeController(hidLister: lister)
        controller.isEnabled = true
        waitUntil("engaged") { controller.state == .activeHighStereo && controller.isKeeperHolding }

        hardware.setStereoHFPAllowed(false)
        waitUntil("blocked and released") {
            controller.state == .blockedByBluetoothHID(devices: ["MX Keys"]) && self.hardware.btfoWrites == [1, 0]
        }
        XCTAssertTrue(controller.isEnabled)
        XCTAssertFalse(controller.isKeeperHolding)

        waitUntil("back in A2DP") { self.hardware.profileName == "tacl" }
        hardware.setStereoHFPAllowed(true)
        waitUntil("re-engaged") { controller.state == .activeHighStereo && self.hardware.btfoWrites == [1, 0, 1] }
        XCTAssertFalse(hardware.recordedEvents.contains { $0.contains("ignored") })
    }

    func testHIDNameLookupIsCachedAcrossListenerStorms() {
        hardware.setStereoHFPAllowed(false)
        let lister = FakeHIDLister.hid("Magic Mouse")
        let controller = makeController(hidLister: lister, hidRefreshInterval: 60)
        waitUntil("names fetched") { controller.connectedHIDDevices == ["Magic Mouse"] }

        for _ in 0..<20 {
            hardware.fireListeners()
            controller.refreshDevices()
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(lister.fetchCount, 1)
    }
}

private extension XCTestCase {
    func waitUntil(
        _ description: String,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping () -> Bool
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting: \(description)", file: file, line: line)
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
    }
}
