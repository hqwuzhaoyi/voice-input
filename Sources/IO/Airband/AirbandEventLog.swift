// Adapted from Airband by Kaeden Murphy (https://tangled.org/kaeden.codes/airband), MIT License.

import Foundation

struct AirbandLogEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let formattedTime: String
    let message: String

    var formattedLine: String {
        "[\(formattedTime)] \(message)"
    }
}

final class AirbandEventLog: @unchecked Sendable {
    static let shared = AirbandEventLog()

    private let lock = NSLock()
    private let formatter: DateFormatter
    private var entries: [AirbandLogEntry] = []
    private var observers: [UUID: @Sendable () -> Void] = [:]
    private let maxEntries = 150

    private init() {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        self.formatter = df
    }

    func log(_ message: String) {
        let now = Date()
        let handlers: [@Sendable () -> Void]
        lock.lock()
        let entry = AirbandLogEntry(
            id: UUID(),
            timestamp: now,
            formattedTime: formatter.string(from: now),
            message: message
        )
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        handlers = Array(observers.values)
        lock.unlock()

        for handler in handlers {
            handler()
        }
    }

    func snapshot() -> [AirbandLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    func formattedLines() -> [String] {
        snapshot().map(\.formattedLine)
    }

    func formattedDump() -> String {
        formattedLines().joined(separator: "\n")
    }

    func clear() {
        let handlers: [@Sendable () -> Void]
        lock.lock()
        entries.removeAll()
        handlers = Array(observers.values)
        lock.unlock()

        for handler in handlers {
            handler()
        }
    }

    @discardableResult
    func addObserver(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        observers[id] = handler
        lock.unlock()
        return id
    }

    func removeObserver(_ id: UUID) {
        lock.lock()
        observers.removeValue(forKey: id)
        lock.unlock()
    }
}
