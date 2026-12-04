import Foundation

/// Atomic JSON-file persistence for dictation history (`~/Library/Application Support/VoiceInput/history.json`).
actor HistoryStore: HistoryStoring {
    private let fileURL: URL
    private let maxEntries: Int
    private var cachedEntries: [TranscriptEntry]?

    init(fileURL: URL? = nil, maxEntries: Int = 500) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                    .appendingPathComponent("Library/Application Support", isDirectory: true)
            self.fileURL = appSupport
                .appendingPathComponent("VoiceInput", isDirectory: true)
                .appendingPathComponent("history.json", isDirectory: false)
        }
        self.maxEntries = max(1, maxEntries)
    }

    func loadEntries() async throws -> [TranscriptEntry] {
        if let cachedEntries {
            return cachedEntries
        }
        let entries = try readFromDisk()
        cachedEntries = entries
        return entries
    }

    func append(_ entry: TranscriptEntry) async throws {
        var entries = try await loadEntries()
        entries.removeAll { $0.id == entry.id }
        entries.insert(entry, at: 0)

        // Keep newest-first by `createdAt`, preserving insertion order (newest appended first) on ties.
        entries = entries.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.createdAt != rhs.element.createdAt {
                    return lhs.element.createdAt > rhs.element.createdAt
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)

        if entries.count > maxEntries {
            entries = Array(entries.prefix(maxEntries))
        }

        try writeToDisk(entries)
        cachedEntries = entries
    }

    func delete(id: UUID) async throws {
        var entries = try await loadEntries()
        entries.removeAll { $0.id == id }
        try writeToDisk(entries)
        cachedEntries = entries
    }

    func clearAll() async throws {
        let empty: [TranscriptEntry] = []
        try writeToDisk(empty)
        cachedEntries = empty
    }

    // MARK: - Disk I/O

    private func readFromDisk() throws -> [TranscriptEntry] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }

        do {
            let data = try Data(contentsOf: fileURL)
            if data.isEmpty {
                return []
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let decoded = try decoder.decode([TranscriptEntry].self, from: data)
            let sorted = decoded.enumerated()
                .sorted { lhs, rhs in
                    if lhs.element.createdAt != rhs.element.createdAt {
                        return lhs.element.createdAt > rhs.element.createdAt
                    }
                    return lhs.offset < rhs.offset
                }
                .map(\.element)
            return Array(sorted.prefix(maxEntries))
        } catch {
            throw VoiceInputError.storageError("读取历史记录失败：\(error.localizedDescription)")
        }
    }

    private func writeToDisk(_ entries: [TranscriptEntry]) throws {
        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(entries)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            throw VoiceInputError.storageError("保存历史记录失败：\(error.localizedDescription)")
        }
    }
}
