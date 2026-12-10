import CellCore
import SwiftUI

struct HostRewritesEditor: View {
    let model: AppModel
    let container: Container
    @Environment(\.dismiss) private var dismiss
    @State private var configuration = HostRewrites()
    @State private var source = ""
    @State private var target = ""
    @State private var checking = false
    @State private var message: String?
    @State private var showOverrideCaution = false
    @State private var conflictingHosts: [String] = []
    @State private var pendingSave: HostRewrites?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Host/DNS Rewriter").font(.title2.weight(.semibold))
            Text("Rewrite a hostname to another name or IP address in \(container.name).")
                .foregroundStyle(.secondary)
            List {
                ForEach(configuration.rules.keys.sorted(), id: \.self) { host in
                    HStack {
                        Text(host)
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        Text(configuration.rules[host] ?? "")
                        Spacer()
                        Button(role: .destructive) { configuration.rules.removeValue(forKey: host) } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless).accessibilityLabel("Remove \(host)")
                    }
                }
            }
            HStack {
                TextField("Hostname", text: $source)
                TextField("Destination hostname or IP", text: $target)
                Button("Add", action: addRule).disabled(source.isEmpty || target.isEmpty)
            }
            Toggle("Retry the original hostname if the destination fails", isOn: $configuration.retryOriginal)
            Toggle("Resolve IPv4 first", isOn: Binding(get: { configuration.preferIPv4 == true },
                                                     set: { configuration.preferIPv4 = $0 }))
            if let message { Text(message).foregroundStyle(.secondary).textSelection(.enabled) }
            HStack {
                Button(checking ? "Checking…" : "Test & Repair", action: test).disabled(checking || configuration.rules.isEmpty)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 610, minHeight: 390)
        .onAppear { configuration = container.settings.hostRewrites }
        .alert("Manual rules override Steam Auto Best-IP Scan", isPresented: $showOverrideCaution) {
            Button("Cancel", role: .cancel) { pendingSave = nil }
            Button("Save Anyway") {
                if let pending = pendingSave { commitSave(pending) }
            }
        } message: {
            Text("You have “Auto-scan best Steam host IPs” turned on. Saving manual rules for \(conflictingHosts.joined(separator: ", ")) will override the auto-scanner for those hosts.")
        }
    }

    private func addRule() {
        var next = configuration
        next.rules[source] = target
        do {
            configuration = try next.validated()
            source = ""
            target = ""
            message = nil
        } catch { message = error.localizedDescription }
    }

    private func test() {
        let config = configuration
        checking = true
        Task { @MainActor in
            defer { checking = false }
            do {
                let missing = try await Task.detached(priority: .utility) { try config.unresolvedTargets() }.value
                if missing.isEmpty { message = "All destinations resolved." }
                else {
                    configuration.retryOriginal = true
                    message = "Couldn’t resolve \(missing.joined(separator: ", ")). Cell will retry the original hostname when a rewrite fails."
                }
            } catch { message = error.localizedDescription }
        }
    }

    private func save() {
        do {
            if !source.isEmpty || !target.isEmpty {
                var next = configuration
                next.rules[source] = target
                configuration = try next.validated()
            }
            let validated = try configuration.validated()
            let current = model.container(container.id) ?? container
            let conflicts = current.settings.steamAutoBestHost
                ? SteamNetworkOptimizer.conflictingManualHosts(in: validated)
                : []
            if !conflicts.isEmpty {
                pendingSave = validated
                conflictingHosts = conflicts
                showOverrideCaution = true
                return
            }
            commitSave(validated)
        } catch { message = error.localizedDescription }
    }

    private func commitSave(_ validated: HostRewrites) {
        do {
            var updated = model.container(container.id) ?? container
            updated.settings.hostRewrites = validated
            let state = model.services.library.state(for: updated)
            let autoRules = updated.settings.steamAutoBestHost ? state.steamAutoHostRules : [:]
            let directHosts = updated.settings.steamAutoBestHost ? Set(state.steamAutoHostDirectHosts) : []
            try updated.settings.hostRewrites.write(for: updated, autoRules: autoRules, directHosts: directHosts)
            try model.services.library.save(updated)
            pendingSave = nil
            model.refresh()
            dismiss()
        } catch { message = error.localizedDescription }
    }
}
