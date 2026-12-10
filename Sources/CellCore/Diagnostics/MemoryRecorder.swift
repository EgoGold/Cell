import Foundation

public struct MemoryRecording: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var title: String
    public var startedAt: Date
    public var endedAt: Date?
    public var samples: [MemorySample]
    public var deepSnapshots: [MemoryDeepSnapshot]
    public var report: MemoryLeakReport

    public init(
        id: UUID = UUID(),
        title: String,
        startedAt: Date,
        endedAt: Date? = nil,
        samples: [MemorySample],
        deepSnapshots: [MemoryDeepSnapshot] = [],
        report: MemoryLeakReport? = nil
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.samples = samples
        self.deepSnapshots = deepSnapshots
        self.report = report ?? MemoryLeakReport.analyze(samples: samples, deepSnapshots: deepSnapshots)
    }
}

public struct MemoryRecordingSummary: Equatable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var title: String
    public var startedAt: Date
    public var endedAt: Date?
    public var durationSeconds: TimeInterval
    public var sampleCount: Int
    public var severity: LeakSeverity
    public var topProcessName: String?
    public var peakFootprintBytes: UInt64
    public var fileURL: URL

    public init(
        id: UUID,
        title: String,
        startedAt: Date,
        endedAt: Date?,
        durationSeconds: TimeInterval,
        sampleCount: Int,
        severity: LeakSeverity,
        topProcessName: String?,
        peakFootprintBytes: UInt64,
        fileURL: URL
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.sampleCount = sampleCount
        self.severity = severity
        self.topProcessName = topProcessName
        self.peakFootprintBytes = peakFootprintBytes
        self.fileURL = fileURL
    }
}

public final class MemoryRecordingStore: @unchecked Sendable {
    public static let maxRetained = 20

    public let directory: URL

    public init(directory: URL = CellPaths.logs.appendingPathComponent("MemoryRecordings", isDirectory: true)) {
        self.directory = directory
    }

    @discardableResult
    public func save(_ recording: MemoryRecording) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = fileURL(for: recording.id)
        try JSONStore.save(recording, to: target)
        pruneExcess()
        return target
    }

    public func list() -> [MemoryRecordingSummary] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        var items: [MemoryRecordingSummary] = []
        for url in urls where url.pathExtension == "json" {
            guard let recording = try? JSONStore.load(MemoryRecording.self, from: url) else { continue }
            let top = recording.report.processSummaries.max { $0.peakFootprintBytes < $1.peakFootprintBytes }
            items.append(MemoryRecordingSummary(
                id: recording.id,
                title: recording.title,
                startedAt: recording.startedAt,
                endedAt: recording.endedAt,
                durationSeconds: recording.report.durationSeconds,
                sampleCount: recording.samples.count,
                severity: recording.report.overallSeverity,
                topProcessName: top?.name,
                peakFootprintBytes: top?.peakFootprintBytes ?? 0,
                fileURL: url
            ))
        }
        items.sort { $0.startedAt > $1.startedAt }
        return items
    }

    public func load(id: UUID) -> MemoryRecording? {
        JSONStore.loadIfPresent(MemoryRecording.self, from: fileURL(for: id))
    }

    public func delete(id: UUID) throws {
        let url = fileURL(for: id)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    @discardableResult
    public func exportMarkdown(id: UUID, to destination: URL? = nil) throws -> URL {
        guard let recording = load(id: id) else {
            throw CocoaError(.fileNoSuchFile)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = destination ?? directory.appendingPathComponent("\(recording.id.uuidString).md")
        let markdown = recording.report.markdownSummary(recordingTitle: recording.title)
        try Data(markdown.utf8).write(to: target, options: .atomic)
        return target
    }

    private func fileURL(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    private func pruneExcess() {
        let all = list()
        guard all.count > Self.maxRetained else { return }
        for obsolete in all.dropFirst(Self.maxRetained) {
            try? FileManager.default.removeItem(at: obsolete.fileURL)
        }
    }
}

public final class MemorySessionRecorder: @unchecked Sendable {
    public static let maxSamples = 1800
    public static let maxDeepSnapshots = 12

    private let lock = NSLock()
    private var id: UUID?
    private var title: String = ""
    private var startedAt: Date?
    private var samples: [MemorySample] = []
    private var deepSnapshots: [MemoryDeepSnapshot] = []

    public init() {}

    public var isRecording: Bool {
        lock.withLock { id != nil }
    }

    public func start(title: String, at timestamp: Date = Date()) {
        lock.withLock {
            self.id = UUID()
            self.title = title
            self.startedAt = timestamp
            self.samples = []
            self.deepSnapshots = []
        }
    }

    public func append(_ sample: MemorySample) {
        lock.withLock {
            guard id != nil else { return }
            samples.append(sample)
            if samples.count > Self.maxSamples {
                // Coarsen oldest pairs so long recordings never consume unbounded memory.
                let half = samples.count / 2
                var compacted: [MemorySample] = []
                compacted.reserveCapacity(samples.count - half / 2)
                for idx in stride(from: 0, to: half, by: 2) {
                    compacted.append(samples[idx])
                }
                compacted.append(contentsOf: samples[half...])
                samples = compacted
            }
        }
    }

    public func appendDeep(_ snapshot: MemoryDeepSnapshot) {
        lock.withLock {
            guard id != nil else { return }
            deepSnapshots.append(snapshot)
            if deepSnapshots.count > Self.maxDeepSnapshots {
                deepSnapshots.removeFirst(deepSnapshots.count - Self.maxDeepSnapshots)
            }
        }
    }

    public func currentReport() -> MemoryLeakReport {
        let (s, d) = lock.withLock { (samples, deepSnapshots) }
        return MemoryLeakReport.analyze(samples: s, deepSnapshots: d)
    }

    public func stop(at timestamp: Date = Date()) -> MemoryRecording? {
        lock.withLock {
            guard let id, let startedAt else { return nil }
            let report = MemoryLeakReport.analyze(samples: samples, deepSnapshots: deepSnapshots)
            let recording = MemoryRecording(
                id: id,
                title: title,
                startedAt: startedAt,
                endedAt: timestamp,
                samples: samples,
                deepSnapshots: deepSnapshots,
                report: report
            )
            self.id = nil
            self.title = ""
            self.startedAt = nil
            self.samples = []
            self.deepSnapshots = []
            return recording
        }
    }
}
