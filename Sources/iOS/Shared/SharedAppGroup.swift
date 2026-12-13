import ActivityKit
import Foundation

/// App Group constants, history container URL, cross-process dictation IPC,
/// and ActivityKit attributes shared across `VoiceInputiOS`, `VoiceInputKeyboard`, and `VoiceInputWidgets`.
enum SharedAppGroup {
    static let identifier = "group.com.shawn.voiceinput.ios"
    static let keychainService = "com.shawn.voiceinput.ios"

    nonisolated(unsafe) static let userDefaults: UserDefaults = UserDefaults(suiteName: identifier) ?? .standard

    static var ipcSnapshotFileURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: identifier)?
            .appendingPathComponent("ipc_snapshot.json", isDirectory: false)
    }

    static var historyFileURL: URL {
        if let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) {
            return containerURL.appendingPathComponent("history.json", isDirectory: false)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("VoiceInput", isDirectory: true)
            .appendingPathComponent("history.json", isDirectory: false)
    }
}

enum DictationIPCPhase: String, Codable, Equatable, Hashable, Sendable {
    case idle
    case starting
    case recording
    case processing
    case ready
    case error
}

struct DictationIPCSnapshot: Codable, Equatable, Sendable {
    var phase: DictationIPCPhase
    var sessionActive: Bool
    var liveTranscript: String
    var pendingInsertText: String?
    var pendingInsertID: UUID?
    var lastError: String?
    var updatedAt: Date
    var audioLevel: Float
    var audioLevels: [Float]
    var duration: TimeInterval
    var isRealtimeConnected: Bool
    var isPolishing: Bool

    enum CodingKeys: String, CodingKey {
        case phase
        case sessionActive
        case liveTranscript
        case pendingInsertText
        case pendingInsertID
        case lastError
        case updatedAt
        case audioLevel
        case audioLevels
        case duration
        case isRealtimeConnected
        case isPolishing
    }

    init(
        phase: DictationIPCPhase = .idle,
        sessionActive: Bool = false,
        liveTranscript: String = "",
        pendingInsertText: String? = nil,
        pendingInsertID: UUID? = nil,
        lastError: String? = nil,
        updatedAt: Date = Date(),
        audioLevel: Float = 0,
        audioLevels: [Float] = [Float](repeating: 0, count: 9),
        duration: TimeInterval = 0,
        isRealtimeConnected: Bool = false,
        isPolishing: Bool = false
    ) {
        self.phase = phase
        self.sessionActive = sessionActive
        self.liveTranscript = liveTranscript
        self.pendingInsertText = pendingInsertText
        self.pendingInsertID = pendingInsertID
        self.lastError = lastError
        self.updatedAt = updatedAt
        self.audioLevel = audioLevel
        self.audioLevels = audioLevels
        self.duration = duration
        self.isRealtimeConnected = isRealtimeConnected
        self.isPolishing = isPolishing
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.phase = try container.decodeIfPresent(DictationIPCPhase.self, forKey: .phase) ?? .idle
        self.sessionActive = try container.decodeIfPresent(Bool.self, forKey: .sessionActive) ?? false
        self.liveTranscript = try container.decodeIfPresent(String.self, forKey: .liveTranscript) ?? ""
        self.pendingInsertText = try container.decodeIfPresent(String.self, forKey: .pendingInsertText)
        self.pendingInsertID = try container.decodeIfPresent(UUID.self, forKey: .pendingInsertID)
        self.lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        self.audioLevel = try container.decodeIfPresent(Float.self, forKey: .audioLevel) ?? 0
        let decodedLevels = try container.decodeIfPresent([Float].self, forKey: .audioLevels) ?? []
        self.audioLevels = decodedLevels.isEmpty ? [Float](repeating: 0, count: 9) : decodedLevels
        self.duration = try container.decodeIfPresent(TimeInterval.self, forKey: .duration) ?? 0
        self.isRealtimeConnected = try container.decodeIfPresent(Bool.self, forKey: .isRealtimeConnected) ?? false
        self.isPolishing = try container.decodeIfPresent(Bool.self, forKey: .isPolishing) ?? false
    }

    static let idle = DictationIPCSnapshot()
}

/// Cross-process state persistence (`UserDefaults`) and Darwin notifications between
/// the host iOS app and its Keyboard / Widget extensions.
enum SharedDictationIPC {
    static let snapshotStorageKey = "com.shawn.voiceinput.ios.ipc_snapshot"

    enum Command {
        static let startRecord = "com.shawn.voiceinput.cmd.startRecord"
        static let toggleRecord = "com.shawn.voiceinput.cmd.toggleRecord"
        static let stopRecord = "com.shawn.voiceinput.cmd.stopRecord"
        static let cancelRecord = "com.shawn.voiceinput.cmd.cancelRecord"
        static let endSession = "com.shawn.voiceinput.cmd.endSession"
        static let ping = "com.shawn.voiceinput.cmd.ping"
        static let settingsChanged = "com.shawn.voiceinput.cmd.settingsChanged"
    }

    enum Event {
        static let stateChanged = "com.shawn.voiceinput.evt.stateChanged"
        static let transcriptReady = "com.shawn.voiceinput.evt.transcriptReady"
    }

    static func loadSnapshot(from defaults: UserDefaults = SharedAppGroup.userDefaults) -> DictationIPCSnapshot {
        let decoder = JSONDecoder()
        if defaults === SharedAppGroup.userDefaults,
           let fileURL = SharedAppGroup.ipcSnapshotFileURL,
           let fileData = try? Data(contentsOf: fileURL),
           let decoded = try? decoder.decode(DictationIPCSnapshot.self, from: fileData) {
            return decoded
        }
        guard let data = defaults.data(forKey: snapshotStorageKey) else {
            return .idle
        }
        return (try? decoder.decode(DictationIPCSnapshot.self, from: data)) ?? .idle
    }

    static func saveSnapshot(_ snapshot: DictationIPCSnapshot, to defaults: UserDefaults = SharedAppGroup.userDefaults) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        if defaults === SharedAppGroup.userDefaults,
           let fileURL = SharedAppGroup.ipcSnapshotFileURL {
            try? data.write(to: fileURL, options: .atomic)
        }
        defaults.set(data, forKey: snapshotStorageKey)
    }

    @discardableResult
    static func consumePendingInsertText(
        matchingID: UUID? = nil,
        in defaults: UserDefaults = SharedAppGroup.userDefaults
    ) -> String? {
        var snapshot = loadSnapshot(from: defaults)
        guard let text = snapshot.pendingInsertText, !text.isEmpty else {
            return nil
        }
        if let matchingID, snapshot.pendingInsertID != matchingID {
            return nil
        }
        snapshot.pendingInsertText = nil
        snapshot.pendingInsertID = nil
        snapshot.updatedAt = Date()
        saveSnapshot(snapshot, to: defaults)
        return text
    }

    /// Formats transcribed text before inserting into an active iOS text field.
    static func formatInsertText(_ text: String, autoReturn: Bool) -> String {
        guard autoReturn else { return text }
        return text.hasSuffix("\n") ? text : text + "\n"
    }

    static func postDarwinNotification(_ name: String) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(center, CFNotificationName(name as CFString), nil, nil, true)
    }
}

/// Lightweight Darwin notification observer wrapper safe under Swift 6 strict concurrency.
final class DarwinNotificationObserver: @unchecked Sendable {
    typealias Handler = @MainActor @Sendable () -> Void

    private final class Box: @unchecked Sendable {
        let callbacks: [String: Handler]

        init(callbacks: [String: Handler]) {
            self.callbacks = callbacks
        }
    }

    private let boxPtr: UnsafeMutableRawPointer

    init(registrations: [(String, Handler)]) {
        var map: [String: Handler] = [:]
        for (name, handler) in registrations {
            map[name] = handler
        }
        let box = Box(callbacks: map)
        let retained = Unmanaged.passRetained(box).toOpaque()
        self.boxPtr = retained

        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for (name, _) in registrations {
            CFNotificationCenterAddObserver(
                center,
                retained,
                { _, observer, cfName, _, _ in
                    guard let observer, let cfName else { return }
                    let rawName = cfName.rawValue as String
                    let box = Unmanaged<Box>.fromOpaque(observer).takeUnretainedValue()
                    Task { @MainActor in
                        box.callbacks[rawName]?()
                    }
                },
                name as CFString,
                nil,
                .deliverImmediately
            )
        }
    }

    deinit {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterRemoveEveryObserver(center, boxPtr)
        Unmanaged<Box>.fromOpaque(boxPtr).release()
    }
}

/// Live Activity state shown on the Dynamic Island and Lock Screen.
struct VoiceInputActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable, Sendable {
        enum Phase: String, Codable, Hashable, Sendable {
            case standby
            case recording
            case processing
            case done
            case error
        }

        var phase: Phase
        var modeLabel: String
        var liveTranscript: String
        var elapsedSeconds: Int
        var audioLevel: Float
    }

    var sessionID: String
}
