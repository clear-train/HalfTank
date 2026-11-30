import Foundation

/// Reads local Antigravity conversation transcripts and optional CLI `statusLine`
/// snapshots without touching credentials, processes, or network endpoints.
actor AntigravityUsageReader {
    private struct CachedTranscript {
        let modifiedAt: Date?
        let fileSize: Int
        let record: AntigravityConversationRecord
    }

    /// Cap single-transcript reads so a runaway log cannot stall background refreshes.
    private static let maximumTranscriptBytes = 64 * 1024 * 1024
    private static let maximumStatusLineBytes = 1 * 1024 * 1024

    private let brainDirectoryURL: URL
    private let statusLineURLs: [URL]
    private var cache: [String: CachedTranscript] = [:]

    init(
        brainDirectoryURL: URL = AntigravityUsageReader.defaultBrainDirectoryURL(),
        statusLineURLs: [URL] = AntigravityUsageReader.defaultStatusLineURLs()
    ) {
        self.brainDirectoryURL = brainDirectoryURL
        self.statusLineURLs = statusLineURLs
    }

    nonisolated static func defaultBrainDirectoryURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("antigravity", isDirectory: true)
            .appendingPathComponent("brain", isDirectory: true)
    }

    nonisolated static func primaryStatusLineURL(
        fileManager: FileManager = .default
    ) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent(AppIdentity.supportDirectoryName, isDirectory: true)
            .appendingPathComponent("antigravity-statusline.json", isDirectory: false)
    }

    nonisolated static func defaultStatusLineURLs(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> [URL] {
        [
            primaryStatusLineURL(fileManager: fileManager),
            homeDirectory
                .appendingPathComponent(".gemini", isDirectory: true)
                .appendingPathComponent("antigravity-cli", isDirectory: true)
                .appendingPathComponent("halftank-statusline.json", isDirectory: false)
        ]
    }

    func readSnapshot(
        now: Date = Date(),
        localCalendar: Calendar = .current
    ) -> AntigravityTelemetrySnapshot {
        let fileManager = FileManager.default
        var isDir: ObjCBool = false
        let hasBrainDir = fileManager.fileExists(atPath: brainDirectoryURL.path, isDirectory: &isDir)
            && isDir.boolValue

        var records: [AntigravityConversationRecord] = []
        if hasBrainDir {
            records = loadConversationRecords(fileManager: fileManager)
        } else {
            cache.removeAll()
        }

        let statusLine = loadNewestStatusLine(fileManager: fileManager, calendar: localCalendar)

        return AntigravityTranscriptParser.aggregate(
            records: records,
            statusLine: statusLine,
            hasTranscriptDirectory: hasBrainDir,
            now: now,
            localCalendar: localCalendar
        )
    }

    private func loadConversationRecords(fileManager: FileManager) -> [AntigravityConversationRecord] {
        guard let children = try? fileManager.contentsOfDirectory(
            at: brainDirectoryURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var activeKeys = Set<String>()
        var records: [AntigravityConversationRecord] = []
        records.reserveCapacity(children.count)

        for folder in children {
            let key = folder.lastPathComponent
            let transcriptURL = folder
                .appendingPathComponent(".system_generated", isDirectory: true)
                .appendingPathComponent("logs", isDirectory: true)
                .appendingPathComponent("transcript.jsonl", isDirectory: false)

            guard let values = try? transcriptURL.resourceValues(
                forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
            ),
                  values.isRegularFile == true,
                  let fileSize = values.fileSize,
                  fileSize > 0,
                  fileSize <= Self.maximumTranscriptBytes else {
                continue
            }

            activeKeys.insert(key)
            let modifiedAt = values.contentModificationDate

            if let cached = cache[key],
               cached.fileSize == fileSize,
               cached.modifiedAt == modifiedAt {
                records.append(cached.record)
                continue
            }

            guard let data = try? Data(contentsOf: transcriptURL, options: [.mappedIfSafe]) else {
                continue
            }
            let parsed = AntigravityTranscriptParser.parseTranscript(data)
            cache[key] = CachedTranscript(modifiedAt: modifiedAt, fileSize: fileSize, record: parsed)
            records.append(parsed)
        }

        // Drop deleted or pruned conversation folders from the in-memory cache.
        if cache.count > activeKeys.count {
            cache = cache.filter { activeKeys.contains($0.key) }
        }

        return records
    }

    private func loadNewestStatusLine(
        fileManager: FileManager,
        calendar: Calendar
    ) -> AntigravityStatusLineSnapshot? {
        var candidates: [(url: URL, modifiedAt: Date)] = []
        for url in statusLineURLs {
            guard let values = try? url.resourceValues(
                forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
            ),
                  values.isRegularFile == true,
                  let size = values.fileSize,
                  size > 0,
                  size <= Self.maximumStatusLineBytes else {
                continue
            }
            candidates.append((url, values.contentModificationDate ?? .distantPast))
        }

        for candidate in candidates.sorted(by: { $0.modifiedAt > $1.modifiedAt }) {
            guard let data = try? Data(contentsOf: candidate.url) else { continue }
            if let snapshot = try? AntigravityStatusLineParser.parse(
                data,
                updatedAt: candidate.modifiedAt,
                calendar: calendar
            ) {
                return snapshot
            }
        }
        return nil
    }
}
