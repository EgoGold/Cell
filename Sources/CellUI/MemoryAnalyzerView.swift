import AppKit
import CellCore
import Charts
import SwiftUI

/// Live memory monitor, session recorder, VM-region analyzer, and Jetsam alert viewer.
struct MemoryAnalyzerCard: View {
    @Bindable var model: AppModel
    var containerFilter: UUID? = nil

    @State private var expandedRecordings: [UUID: MemoryRecording] = [:]
    @State private var expandedDeepPIDs: Set<pid_t> = []
    @State private var showJetsam = false

    private var latestProcesses: [ProcessMemorySnapshot] {
        let all = model.latestMemorySample?.processes ?? []
        guard let containerFilter else { return all }
        return all.filter { $0.containerID == containerFilter }
    }

    private var filteredReport: MemoryLeakReport? {
        guard !model.liveMemoryHistory.isEmpty else { return nil }
        guard let containerFilter else { return model.liveMemoryReport }
        let filteredSamples = model.liveMemoryHistory.map { sample in
            MemorySample(
                timestamp: sample.timestamp,
                system: sample.system,
                processes: sample.processes.filter { $0.containerID == containerFilter }
            )
        }
        let pids = Set(latestProcesses.map(\.pid))
        let deep = pids.flatMap { model.memoryDeepSnapshots[$0] ?? [] }
        return MemoryLeakReport.analyze(samples: filteredSamples, deepSnapshots: deep)
    }

    private var summaryByID: [String: ProcessLeakSummary] {
        Dictionary((filteredReport?.processSummaries ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        SectionCard("Memory Analyzer & Recorder", systemImage: "memorychip") {
            systemMemoryHeader
            controlsRow
            if let report = filteredReport, report.overallSeverity >= .suspectedLeak {
                leakWarningBanner(report)
            }
            chartSection
            processListSection
            savedRecordingsSection
            jetsamSection
        }
        .onAppear { model.beginMemoryMonitoring() }
        .onDisappear { model.endMemoryMonitoring() }
    }

    @ViewBuilder
    private var systemMemoryHeader: some View {
        if let system = model.latestMemorySample?.system {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Text("\(formatBytes(system.usedBytes)) / \(formatBytes(system.totalBytes)) used")
                        .font(.headline)
                        .monospacedDigit()
                    Badge(text: system.pressureLevel.displayName, color: pressureColor(system.pressureLevel))
                    Spacer(minLength: 0)
                    if system.swapUsedBytes > 0 {
                        Text("Swap \(formatBytes(system.swapUsedBytes))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                GeometryReader { proxy in
                    let total = max(Double(system.totalBytes), 1)
                    let wiredW = max(0, proxy.size.width * CGFloat(Double(system.wiredBytes) / total))
                    let activeW = max(0, proxy.size.width * CGFloat(Double(system.activeBytes) / total))
                    let compW = max(0, proxy.size.width * CGFloat(Double(system.compressedBytes) / total))
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.08))
                        HStack(spacing: 1) {
                            Rectangle().fill(Color.red.opacity(0.85)).frame(width: wiredW)
                            Rectangle().fill(Color.accentColor.opacity(0.85)).frame(width: activeW)
                            Rectangle().fill(Color.orange.opacity(0.85)).frame(width: compW)
                        }
                        .clipShape(Capsule())
                    }
                }
                .frame(height: 10)
                HStack(spacing: 14) {
                    legendDot("Wired", bytes: system.wiredBytes, color: .red)
                    legendDot("Active", bytes: system.activeBytes, color: .accentColor)
                    legendDot("Compressed", bytes: system.compressedBytes, color: .orange)
                    legendDot("Available", bytes: system.availableBytes, color: .secondary.opacity(0.5))
                }
                .font(.caption)
            }
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Sampling system and Wine memory…")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func legendDot(_ title: String, bytes: UInt64, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(LocalizedStringKey(title)).foregroundStyle(.secondary)
            Text(formatBytes(bytes)).monospacedDigit()
        }
    }

    private var controlsRow: some View {
        HStack(spacing: 10) {
            if model.isRecordingMemory {
                Button {
                    model.stopAndSaveMemoryRecording()
                } label: {
                    Label("Stop & Save", systemImage: "stop.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                if let startedAt = model.memoryRecordingStartedAt {
                    Text("\(model.memoryRecordingTitle ?? "Recording") · \(elapsedText(since: startedAt))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            } else {
                Button {
                    model.startMemoryRecording()
                } label: {
                    Label("Start Recording", systemImage: "record.circle")
                }
                .buttonStyle(.borderedProminent)
            }

            if let top = latestProcesses.first(where: { $0.role == .game }) ?? latestProcesses.first(where: { $0.role != .cell }) ?? latestProcesses.first {
                Button {
                    expandedDeepPIDs.insert(top.pid)
                    model.captureDeepMemorySnapshot(pid: top.pid, name: top.name)
                } label: {
                    if model.analyzingMemoryPID == top.pid {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Analyze Top Process", systemImage: "magnifyingglass")
                    }
                }
                .disabled(model.analyzingMemoryPID != nil)
            }

            Spacer(minLength: 0)

            Toggle("Auto-record games", isOn: Binding(
                get: { model.settings.autoRecordMemory },
                set: { enabled in model.updateSettings { $0.autoRecordMemory = enabled } }
            ))
            .toggleStyle(.checkbox)
            .controlSize(.small)
        }
    }

    private func leakWarningBanner(_ report: MemoryLeakReport) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(severityColor(report.overallSeverity))
                Text(report.overallSeverity.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(severityColor(report.overallSeverity))
            }
            ForEach(report.highlights.prefix(3), id: \.self) { line in
                Text(line)
                    .font(.caption)
                    .foregroundStyle(.primary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(severityColor(report.overallSeverity).opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private struct ChartPoint: Identifiable {
        let id: String
        let elapsedSeconds: Double
        let series: String
        let megabytes: Double
    }

    @ViewBuilder
    private var chartSection: some View {
        let points = buildChartPoints(from: model.liveMemoryHistory, processLimit: 4)
        if !points.isEmpty {
            Chart(points) { point in
                LineMark(
                    x: .value("Time", point.elapsedSeconds),
                    y: .value("Memory (MB)", point.megabytes)
                )
                .foregroundStyle(by: .value("Series", point.series))
            }
            .chartYAxisLabel("MB")
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 5)) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let sec = value.as(Double.self) {
                            Text("\(Int(sec))s").monospacedDigit()
                        }
                    }
                }
            }
            .frame(height: 150)
        }
    }

    private func buildChartPoints(from samples: [MemorySample], processLimit: Int) -> [ChartPoint] {
        guard samples.count >= 2, let t0 = samples.first?.timestamp else { return [] }
        let allowedIDs: Set<String>
        if let containerFilter {
            var peakByID: [String: UInt64] = [:]
            for s in samples {
                for p in s.processes where p.containerID == containerFilter {
                    peakByID[p.id] = max(peakByID[p.id] ?? 0, p.footprintBytes)
                }
            }
            allowedIDs = Set(peakByID.sorted { $0.value > $1.value }.prefix(processLimit).map(\.key))
        } else {
            var peakByID: [String: UInt64] = [:]
            for s in samples {
                for p in s.processes {
                    peakByID[p.id] = max(peakByID[p.id] ?? 0, p.footprintBytes)
                }
            }
            allowedIDs = Set(peakByID.sorted { $0.value > $1.value }.prefix(processLimit).map(\.key))
        }

        var points: [ChartPoint] = []
        points.reserveCapacity(samples.count * (processLimit + 1))
        let mb = 1024.0 * 1024.0
        for (idx, sample) in samples.enumerated() {
            let t = sample.timestamp.timeIntervalSince(t0)
            points.append(ChartPoint(
                id: "wired-\(idx)",
                elapsedSeconds: t,
                series: "System Wired",
                megabytes: Double(sample.system.wiredBytes) / mb
            ))
            for proc in sample.processes where allowedIDs.contains(proc.id) {
                points.append(ChartPoint(
                    id: "\(proc.id)-\(idx)",
                    elapsedSeconds: t,
                    series: "\(proc.name) (\(proc.pid))",
                    megabytes: Double(proc.footprintBytes) / mb
                ))
            }
        }
        return points
    }

    @ViewBuilder
    private var processListSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Tracked Processes")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            if latestProcesses.isEmpty {
                Text(containerFilter == nil ? "Only Cell is tracked right now." : "No running Wine processes in this layer.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(latestProcesses.prefix(12)) { proc in
                    let summary = summaryByID[proc.id]
                    let snapshots = model.memoryDeepSnapshots[proc.pid] ?? []
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(proc.name)
                                .lineLimit(1)
                            Badge(text: proc.role.displayName, color: roleColor(proc.role))
                            if let summary, summary.severity >= .elevated {
                                Badge(text: summary.severity.displayName, color: severityColor(summary.severity))
                            }
                            Text("PID \(proc.pid)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            VStack(alignment: .trailing, spacing: 1) {
                                Text(formatBytes(proc.footprintBytes))
                                    .font(.callout.monospacedDigit())
                                if let summary, abs(summary.slopeBytesPerMinute) >= 1_048_576 {
                                    Text(String(format: "%+.1f MB/min", summary.slopeBytesPerMinute / (1024 * 1024)))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(severityColor(summary.severity))
                                } else {
                                    Text("Peak \(formatBytes(max(proc.footprintBytes, proc.peakFootprintBytes)))")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if proc.diskWriteBytes > 0 {
                                Text("W \(formatBytes(proc.diskWriteBytes))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Button {
                                expandedDeepPIDs.insert(proc.pid)
                                model.captureDeepMemorySnapshot(pid: proc.pid, name: proc.name)
                            } label: {
                                if model.analyzingMemoryPID == proc.pid {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text("Analyze")
                                }
                            }
                            .controlSize(.small)
                            .disabled(model.analyzingMemoryPID != nil)
                        }

                        if !snapshots.isEmpty {
                            DisclosureGroup(
                                isExpanded: Binding(
                                    get: { expandedDeepPIDs.contains(proc.pid) },
                                    set: { open in
                                        if open { expandedDeepPIDs.insert(proc.pid) }
                                        else { expandedDeepPIDs.remove(proc.pid) }
                                    }
                                )
                            ) {
                                deepSnapshotDetail(snapshots: snapshots)
                            } label: {
                                let latest = snapshots.last!
                                Text("VM Breakdown: \(latest.totalRegions) regions · dirty \(formatBytes(latest.totalDirtyBytes)) · swapped \(formatBytes(latest.totalSwappedBytes))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.leading, 12)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        }
    }

    @ViewBuilder
    private func deepSnapshotDetail(snapshots: [MemoryDeepSnapshot]) -> some View {
        if let latest = snapshots.last {
            let categories = latest.bytesByCategory(preferDirtyAndSwapped: true)
            VStack(alignment: .leading, spacing: 6) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), alignment: .leading)], alignment: .leading, spacing: 4) {
                    ForEach(VMRegionCategory.allCases) { category in
                        let bytes = categories[category] ?? 0
                        if bytes > 0 {
                            HStack(spacing: 4) {
                                Text(category.rawValue + ":").foregroundStyle(.secondary)
                                Text(formatBytes(bytes)).monospacedDigit()
                            }
                            .font(.caption)
                        }
                    }
                }
                if snapshots.count >= 2, let first = snapshots.first {
                    let diff = MemoryDeepDiff.diff(from: first, to: latest)
                    Text("Growth over \(Int(diff.elapsedSeconds.rounded()))s: regions \(diff.totalRegionCountDelta >= 0 ? "+\(diff.totalRegionCountDelta)" : "\(diff.totalRegionCountDelta)"), dirty \(signedBytes(diff.totalDirtyDeltaBytes))")
                        .font(.caption.weight(.medium))
                    ForEach(diff.regionDeltas.prefix(6)) { delta in
                        HStack(spacing: 8) {
                            Text(delta.regionType).font(.caption.monospaced()).lineLimit(1)
                            Spacer()
                            Text("D+S \(signedBytes(delta.dirtyAndSwappedDeltaBytes))")
                                .font(.caption.monospacedDigit())
                            Text("Res \(signedBytes(delta.residentDeltaBytes))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text("\(delta.regionCountDelta >= 0 ? "+\(delta.regionCountDelta)" : "\(delta.regionCountDelta)") reg")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    ForEach(latest.regions.prefix(6)) { region in
                        HStack(spacing: 8) {
                            Text(region.regionType).font(.caption.monospaced()).lineLimit(1)
                            Spacer()
                            Text("D+S \(formatBytes(region.dirtyAndSwappedBytes))").font(.caption.monospacedDigit())
                            Text("Res \(formatBytes(region.residentBytes))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text("\(region.regionCount) reg").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.top, 4)
        }
    }

    @ViewBuilder
    private var savedRecordingsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Saved Recordings")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button { model.refreshSavedMemoryRecordings() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help("Refresh recordings")
            }
            if model.savedMemoryRecordings.isEmpty {
                Text("No saved recordings yet. Start recording to diagnose gradual leaks.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.savedMemoryRecordings.prefix(8)) { summary in
                    DisclosureGroup(
                        isExpanded: Binding(
                            get: { expandedRecordings[summary.id] != nil },
                            set: { open in
                                if open {
                                    expandedRecordings[summary.id] = model.loadMemoryRecording(id: summary.id)
                                } else {
                                    expandedRecordings.removeValue(forKey: summary.id)
                                }
                            }
                        )
                    ) {
                        if let recording = expandedRecordings[summary.id] {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(recording.report.highlights, id: \.self) { item in
                                    Text("• " + item).font(.caption)
                                }
                                let points = buildChartPoints(from: recording.samples, processLimit: 3)
                                if !points.isEmpty {
                                    Chart(points) { point in
                                        LineMark(
                                            x: .value("Time", point.elapsedSeconds),
                                            y: .value("Memory (MB)", point.megabytes)
                                        )
                                        .foregroundStyle(by: .value("Series", point.series))
                                    }
                                    .frame(height: 110)
                                }
                            }
                            .padding(.top, 4)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Text(summary.title).lineLimit(1)
                            Badge(text: summary.severity.displayName, color: severityColor(summary.severity))
                            Text("\(Int(summary.durationSeconds.rounded()))s · \(summary.sampleCount) samples")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if summary.peakFootprintBytes > 0 {
                                Text("Peak \(formatBytes(summary.peakFootprintBytes))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { model.exportMemoryRecording(id: summary.id) } label: {
                                Image(systemName: "square.and.arrow.up")
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                            .help("Export Report…")
                            Button { NSWorkspace.shared.activateFileViewerSelecting([summary.fileURL]) } label: {
                                Image(systemName: "folder")
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                            .help("Show in Finder")
                            Button(role: .destructive) {
                                expandedRecordings.removeValue(forKey: summary.id)
                                model.deleteMemoryRecording(id: summary.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                            .help("Delete Recording")
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var jetsamSection: some View {
        DisclosureGroup(isExpanded: $showJetsam) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Spacer()
                    Button("Refresh") { model.refreshJetsamEvents() }
                        .controlSize(.small)
                }
                if model.recentJetsamEvents.isEmpty {
                    Text("No macOS Jetsam memory pressure reports found.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.recentJetsamEvents.prefix(5)) { record in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(record.timestamp.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption.weight(.medium))
                                if let largest = record.largestProcess {
                                    Text("Largest: \(largest)")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                                Spacer()
                                Text("Wired \(formatBytes(record.wiredBytes)) · Compressed \(formatBytes(record.compressedBytes))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(record.notableProcesses.prefix(4)) { proc in
                                HStack(spacing: 8) {
                                    Text("\(proc.name) (\(proc.pid))").font(.caption.monospaced())
                                    Spacer()
                                    Text("\(formatBytes(proc.footprintBytes)) (CPU \(formatBytes(proc.internalBytes)) + GPU/IO \(formatBytes(proc.nonInternalBytes)), \(proc.regionCount) reg)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
            .padding(.top, 4)
        } label: {
            Text("macOS Memory Alerts (Jetsam · \(model.recentJetsamEvents.count))")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
        }
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .memory)
    }

    private func signedBytes(_ bytes: Int64) -> String {
        if bytes == 0 { return "0 KB" }
        let sign = bytes > 0 ? "+" : "-"
        let mag = bytes == Int64.min ? Int64.max : abs(bytes)
        return sign + ByteCountFormatter.string(fromByteCount: mag, countStyle: .memory)
    }

    private func elapsedText(since date: Date) -> String {
        let elapsed = max(0, Int(Date().timeIntervalSince(date)))
        return String(format: "%d:%02d", elapsed / 60, elapsed % 60)
    }

    private func pressureColor(_ level: MemoryPressureLevel) -> Color {
        switch level {
        case .normal: return .green
        case .warning: return .orange
        case .critical: return .red
        }
    }

    private func severityColor(_ severity: LeakSeverity) -> Color {
        switch severity {
        case .healthy: return .green
        case .elevated: return .yellow
        case .suspectedLeak: return .orange
        case .criticalLeak: return .red
        }
    }

    private func roleColor(_ role: ProcessMemoryRole) -> Color {
        switch role {
        case .cell: return .secondary
        case .game: return .accentColor
        case .steam: return .indigo
        case .wineHelper: return .teal
        case .other: return .gray
        }
    }
}
