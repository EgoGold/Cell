import AppKit
import CellCore
import SwiftUI

struct ContainerUsageView: View {
    let model: AppModel
    let container: Container
    var didClean: () -> Void = {}
    @State private var storageRevision = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacing) {
                let running = model.runningPrograms(in: container)
                SectionCard("Running now", systemImage: "play.circle") {
                    if running.isEmpty {
                        Text("No programs are running in this layer.").foregroundStyle(.secondary)
                    } else {
                        ForEach(running, id: \.self) { process in
                            RunningProgramRow(model: model, container: container, process: process)
                        }
                        HStack {
                            if model.isStoppingSteam(in: container) || running.contains(where: { $0.executableName == "steam.exe" }) {
                                Button(model.steamQuitTitle(in: container)) { model.quitSteam(in: container) }
                            }
                            Button("Stop Everything", role: .destructive) { model.stopAll(in: container) }
                        }
                    }
                }
                if container.platform == .windows {
                    ContainerStorageCard(model: model, container: container, revision: storageRevision)
                }
                MemoryAnalyzerCard(model: model, containerFilter: container.id)
                ContainerCleanupCard(model: model, container: container) {
                    storageRevision += 1
                    didClean()
                }
            }
            .padding(24)
            .frame(maxWidth: 900, alignment: .leading)
        }
    }
}

struct ContainerStorageCard: View {
    let model: AppModel
    let container: Container
    let revision: Int
    @State private var breakdown: ContainerStorageBreakdown?

    private struct Segment: Identifiable {
        let id: String
        let label: String
        let bytes: Int64
        let color: Color
    }

    private var segments: [Segment] {
        guard let breakdown else { return [] }
        return [
            Segment(id: "games", label: "Games", bytes: breakdown.gamesBytes, color: .accentColor),
            Segment(id: "steam", label: "Steam", bytes: breakdown.steamClientBytes, color: .indigo),
            Segment(id: "system", label: "Windows & Apps", bytes: breakdown.systemAndAppsBytes, color: .teal),
            Segment(id: "caches", label: "Logs & Caches", bytes: breakdown.logsAndCachesBytes, color: .orange)
        ]
    }

    var body: some View {
        SectionCard("Storage", systemImage: "internaldrive") {
            HStack {
                if let breakdown {
                    Text(breakdown.totalBytes.byteDescription)
                        .font(.headline)
                        .monospacedDigit()
                } else {
                    ProgressView().controlSize(.small)
                    Text("Calculating layer storage…")
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            if let breakdown, breakdown.totalBytes > 0 {
                let nonZero = segments.filter { $0.bytes > 0 }
                let sum = max(Int64(1), nonZero.reduce(0) { $0 + $1.bytes })
                GeometryReader { proxy in
                    HStack(spacing: 2) {
                        ForEach(nonZero) { segment in
                            let proportion = CGFloat(segment.bytes) / CGFloat(sum)
                            Rectangle()
                                .fill(segment.color)
                                .frame(width: max(4, (proxy.size.width - CGFloat(max(0, nonZero.count - 1) * 2)) * proportion))
                        }
                    }
                    .clipShape(Capsule())
                }
                .frame(height: 10)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), alignment: .leading)], alignment: .leading, spacing: 8) {
                    ForEach(segments) { segment in
                        HStack(spacing: 6) {
                            Circle().fill(segment.color).frame(width: 8, height: 8)
                            Text(LocalizedStringKey(segment.label)).foregroundStyle(.secondary)
                            Text(segment.bytes.byteDescription).monospacedDigit()
                        }
                        .font(.callout)
                    }
                }
            }
        }
        .task(id: TaskKey(containerID: container.id, revision: revision)) {
            breakdown = nil
            let container = container
            let executables = Set(model.apps(in: container).flatMap(ProgramSettings.programs(of:)))
            let measured = await Task.detached(priority: .utility) {
                let plan = ContainerCleanup.plan(for: container, ageScope: .all, appExecutableNames: executables)
                return ContainerStorageBreakdown.measure(for: container, cleanupPlan: plan)
            }.value
            if !Task.isCancelled {
                breakdown = measured
            }
        }
    }

    private struct TaskKey: Hashable {
        let containerID: UUID
        let revision: Int
    }
}

struct RunningProgramRow: View {
    let model: AppModel
    let container: Container
    let process: WineProcess
    @State private var hovered = false
    @FocusState private var focused: Bool

    private var stopping: Bool {
        process.executableName == "steam.exe" ? model.isStoppingSteam(in: container) : model.isStopping(process)
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "circle.fill").font(.caption2).foregroundStyle(.green)
            Text(process.executable.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? process.executable)
                .lineLimit(1)
            Text(process.executable).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Button(stopping ? "Force Quit" : "Stop") { model.stop(process) }
                .controlSize(.small)
                .focused($focused)
                .opacity(hovered || stopping || focused ? 1 : 0)
                .help("Stop this process (PID \(process.pid))")
                .accessibilityLabel(stopping ? "Force quit \(process.executableName)" : "Stop \(process.executableName)")
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .contextMenu {
            Button(stopping ? "Force Quit" : "Stop") { model.stop(process) }
        }
        .disabled(process.startedAt == nil)
    }
}

struct ContainerCleanupCard: View {
    let model: AppModel
    let container: Container
    var didClean: () -> Void = {}
    var showContainerName = false
    @State private var ageScope: ContainerCleanup.AgeScope = .all
    @State private var selectedCategories = Set(ContainerCleanup.Category.allCases.filter(\.defaultSelected))
    @State private var plan: ContainerCleanup.Plan?
    @State private var confirmation = false
    @State private var cleaning = false
    @State private var report: String?
    @State private var revision = 0

    private var busy: Bool {
        !model.runningPrograms(in: container).isEmpty
            || model.sessions.values.contains { $0.plan.container.id == container.id && $0.isRunning }
    }

    private var selectedPlan: ContainerCleanup.Plan {
        (plan ?? ContainerCleanup.Plan(candidates: [])).filtered(categories: selectedCategories)
    }

    var body: some View {
        SectionCard(showContainerName ? "Trash · \(container.name)" : "Trash", systemImage: "trash") {
            HStack(spacing: 10) {
                if let plan {
                    if plan.candidates.isEmpty {
                        Text("No cleanup candidates").font(.headline)
                    } else if selectedPlan.candidates.isEmpty {
                        Text("0 bytes selected · \(plan.bytes.byteDescription) available")
                            .font(.headline)
                            .monospacedDigit()
                    } else {
                        Text("\(selectedPlan.bytes.byteDescription) selected (\(selectedPlan.candidates.count) items)")
                            .font(.headline)
                            .monospacedDigit()
                    }
                } else {
                    ProgressView().controlSize(.small)
                    Text("Checking for temporary files and caches…")
                }
                Spacer(minLength: 0)
                Picker("Age", selection: $ageScope) {
                    ForEach(ContainerCleanup.AgeScope.allCases) { scope in
                        Text(LocalizedStringKey(scope.shortLabel)).tag(scope)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 160)
                .disabled(cleaning)
                Button { revision += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .help("Scan again").accessibilityLabel("Scan again")
                    .disabled(plan == nil || cleaning)
                Button(cleaning ? "Cleaning…" : "Clean Selected…") { confirmation = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedPlan.candidates.isEmpty || busy || cleaning)
            }
            if let plan, !plan.candidates.isEmpty {
                HStack(spacing: 12) {
                    Text("\(plan.candidates.count) items (\(plan.bytes.byteDescription)) total")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Select Safe") {
                        selectedCategories = Set(ContainerCleanup.Category.allCases.filter(\.defaultSelected))
                    }
                    .controlSize(.small)
                    .buttonStyle(.link)
                    Button("Select All") {
                        selectedCategories = Set(ContainerCleanup.Category.allCases)
                    }
                    .controlSize(.small)
                    .buttonStyle(.link)
                }
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(ContainerCleanup.Category.allCases) { category in
                        let files = plan.candidates(in: category)
                        if !files.isEmpty {
                            let bytes = plan.bytes(in: category)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .top, spacing: 10) {
                                    Toggle(isOn: categoryBinding(category)) {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(LocalizedStringKey(category.rawValue))
                                            Text(category.summary)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .toggleStyle(.checkbox)
                                    .disabled(cleaning)
                                    Spacer(minLength: 8)
                                    Text("\(files.count) items · \(bytes.byteDescription)")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                                DisclosureGroup("Inspect \(files.count) item\(files.count == 1 ? "" : "s")") {
                                    let sorted = files.sorted { $0.bytes > $1.bytes }
                                    VStack(alignment: .leading, spacing: 4) {
                                        ForEach(sorted.prefix(12)) { item in
                                            HStack(spacing: 8) {
                                                Text(item.relativePath)
                                                    .font(.caption.monospaced())
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                                Spacer(minLength: 8)
                                                Text(item.bytes.byteDescription)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .monospacedDigit()
                                                Button {
                                                    NSWorkspace.shared.activateFileViewerSelecting([item.url])
                                                } label: {
                                                    Image(systemName: "folder")
                                                }
                                                .buttonStyle(.borderless)
                                                .controlSize(.small)
                                                .help("Show in Finder")
                                            }
                                        }
                                        if sorted.count > 12 {
                                            Text("… and \(sorted.count - 12) more items")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.leading, 20)
                                    .padding(.top, 4)
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.leading, 22)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            Text(report ?? (busy ? "Quit the running programs in this layer before cleaning."
                                : "Moves selected items to the macOS Trash. Games, saves, registry and Steam/Xbox logins stay untouched."))
                .foregroundStyle(.secondary)
        }
        .task(id: ScanKey(containerID: container.id, revision: revision, scope: ageScope)) {
            plan = nil
            let container = container
            let scope = ageScope
            let executables = Set(model.apps(in: container).flatMap(ProgramSettings.programs(of:)))
            let result = await Task.detached(priority: .utility) {
                ContainerCleanup.plan(for: container, ageScope: scope, appExecutableNames: executables)
            }.value
            if !Task.isCancelled { plan = result }
        }
        .alert("Move selected files to the Trash?", isPresented: $confirmation, presenting: selectedPlan) { review in
            Button("Move to Trash", role: .destructive) { clean(review) }
            Button("Cancel", role: .cancel) {}
        } message: { review in
            Text("Move \(review.candidates.count) items (\(review.bytes.byteDescription)) from “\(container.name)” to the macOS Trash. Empty the Trash when you’re ready to reclaim the space.")
        }
    }

    private struct ScanKey: Hashable {
        let containerID: UUID
        let revision: Int
        let scope: ContainerCleanup.AgeScope
    }

    private func categoryBinding(_ category: ContainerCleanup.Category) -> Binding<Bool> {
        Binding(
            get: { selectedCategories.contains(category) },
            set: { enabled in
                if enabled { selectedCategories.insert(category) }
                else { selectedCategories.remove(category) }
            }
        )
    }

    private func clean(_ review: ContainerCleanup.Plan) {
        guard !busy, !cleaning, !review.candidates.isEmpty else { return }
        cleaning = true
        let container = container
        model.perform("Cleaning “\(container.name)”", destination: .container(container.id)) { _ in
            defer {
                cleaning = false
                revision += 1
                didClean()
            }
            let result = try await Task.detached(priority: .utility) {
                try ContainerCleanup.moveToTrash(review, in: container)
            }.value
            report = result.skipped == 0
                ? "Moved \(result.moved) items to the Trash."
                : "Moved \(result.moved) items to the Trash. Skipped \(result.skipped) items that changed or couldn't be moved."
        }
    }
}
