import SwiftUI
import AppKit
import CellCore

/// Receives files opened from Finder (double-clicked .exe/.msi, dropped on the Dock icon).
public final class CellAppDelegate: NSObject, NSApplicationDelegate {
    public override init() { super.init() }

    public func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in AppModel.shared.open(urls) }
    }

    /// Design snapshots (`CELL_UI_SNAPSHOT`) render without showing anything: no Dock icon, no activation,
    /// and the window stays transparent (see SnapshotWindowHider).
    public func applicationWillFinishLaunching(_ notification: Notification) {
        if ProcessInfo.processInfo.environment["CELL_UI_SNAPSHOT"] != nil { NSApp.setActivationPolicy(.accessory) }
    }

    /// Closing the window quits Cell, unless a game, Steam or a download is still running: then Cell
    /// stays in the menu bar (to quit them or open Steam Friends) and quits by itself once they stop.
    /// Clicking the Dock icon (or opening Cell again) always shows the window, also after it was closed while
    /// a game or download kept Cell running — it used to stay in the Dock with no window.
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        MainActor.assumeIsolated { AppModel.shared.showMainWindow() }
        return false
    }

    /// Cell always starts with its window, whatever macOS restored from the last session.
    public func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["CELL_UI_SNAPSHOT"] == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            MainActor.assumeIsolated {
                if !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) { AppModel.shared.showMainWindow() }
            }
        }
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        MainActor.assumeIsolated {
            let model = AppModel.shared
            if model.hasBackgroundWork {
                model.quitWhenIdle = true
                return false
            }
            return true
        }
    }
}

/// All of Cell's scenes, used by the @main app.
public struct CellScenes: Scene {
    @State private var model = AppModel.shared

    public init() {}

    /// The designed menu bar icon (Resources/StatusIcon.png), drawn as a template so it matches the menu bar.
    static let statusIcon: NSImage? = {
        guard let url = Bundle.main.url(forResource: "StatusIcon", withExtension: "png")
                ?? CellPaths.bundledResource("Resources/StatusIcon.png"),
              let image = NSImage(contentsOf: url) else { return nil }
        let scale = 14 / max(image.size.width, image.size.height)
        image.size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        image.isTemplate = true
        return image
    }()

    public var body: some Scene {
        WindowGroup("Cell", id: "main") {
            RootView(model: model)
                .environment(\.locale, model.settings.interfaceLanguage.locale())
        }
        .defaultSize(width: 1180, height: 760)
        // The main window opens at every launch, even when macOS restored a session without windows (Cell then sat
        // in the Dock with nothing to click).
        .defaultLaunchBehavior(.presented)
        .commands {
            PreferencesCommands()
            CommandGroup(replacing: .newItem) {
                Button("New Compatibility Layer…") { model.showNewContainer = true }.keyboardShortcut("n", modifiers: [.command, .shift])
                Button("Add Program or Installer…") {
                    model.open(Panels.chooseFiles(title: "Choose a Windows program or installer",
                                                  extensions: ["exe", "msi", "lnk"], multiple: true))
                }
                .keyboardShortcut("o")
                Button("Add App Folder…") {
                    model.open(Panels.chooseFiles(title: "Choose the folder of a Windows app or game", allowFolders: true, allowFiles: false, multiple: true))
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            }
            CommandMenu("Library") {
                Button("Look for New Apps") { for container in model.containers { model.rescan(container) } }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Divider()
                Button("Engines") { model.selection = .engines }.keyboardShortcut("1", modifiers: [.command, .option])
                Button("Plugins") { model.selection = .plugins }.keyboardShortcut("2", modifiers: [.command, .option])
                Button("Network") { model.selection = .network }.keyboardShortcut("3", modifiers: [.command, .option])
            }
        }

        Window("Preferences", id: "preferences") {
            PreferencesView(model: model)
                .environment(\.locale, model.settings.interfaceLanguage.locale())
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowResizability(.contentSize)
        .commandsRemoved()

        // A running virtual machine's display.
        WindowGroup("Virtual Machine", id: "vm", for: UUID.self) { $machineID in
            VirtualMachineWindow(model: model, machineID: machineID)
                .environment(\.locale, model.settings.interfaceLanguage.locale())
        }
        .defaultSize(width: 1280, height: 820)

        MenuBarExtra {
            MenuBarContent(model: model)
                .environment(\.locale, model.settings.interfaceLanguage.locale())
        } label: {
            if let icon = Self.statusIcon {
                Image(nsImage: icon)
            } else {
                Image(systemName: "chevron.left.circle.fill")
            }
        }
    }
}

private struct PreferencesCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Preferences…") { openWindow(id: "preferences") }
                .keyboardShortcut(",", modifiers: .command)
        }
    }
}

struct MenuBarContent: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let running = model.apps.filter { model.isRunning($0) }
        let machines = model.virtualMachines.filter { model.isRunning($0) }
        if running.isEmpty && machines.isEmpty {
            Text("Nothing running")
        } else {
            ForEach(running) { app in
                Button("\(model.isStopping(app) ? "Force Quit" : "Quit") \(app.name)") { model.stop(app) }
            }
            ForEach(machines) { machine in
                Button("Shut Down \(machine.name)") { model.shutDown(machine) }
            }
        }
        Divider()
        if let recent = model.recentApps.first {
            Button("Play \(recent.name)") { model.launch(recent) }
        }
        Divider()
        Button("Open Cell") { model.showMainWindow() }
        Button("Preferences…") {
            NSApp.activate()
            openWindow(id: "preferences")
        }
        Button("Quit Cell") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

/// Cell's preferences as a page in the main window for design snapshots.
struct SettingsPage: View {
    let model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacing) {
                Text("Preferences").font(.largeTitle.weight(.bold))
                GeneralSettingsForm(model: model)
                    .frame(maxWidth: 700)
                Text("Each compatibility layer has its own settings (display, input, language, Steam) on its page.")
                    .foregroundStyle(.secondary)
            }
            .padding(24)
            .frame(maxWidth: 900, alignment: .leading)
        }
        .navigationTitle("Preferences")
    }
}

struct PreferencesView: View {
    let model: AppModel

    var body: some View {
        TabView {
            GeneralSettingsForm(model: model)
                .tabItem { Label("General", systemImage: "gearshape") }

            VStack(spacing: 10) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 64, height: 64)
                    .accessibilityHidden(true)
                Text("Cell").font(.title.weight(.bold))
                Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.3") preview").foregroundStyle(.secondary)
                Text("Built on Wine, DXMT, D3DMetal (Apple Game Porting Toolkit), DXVK, MoltenVK and Apple's Virtualization framework.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
            }
            .padding(30)
            .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 560, height: 420)
    }
}

struct GeneralSettingsForm: View {
    let model: AppModel

    var body: some View {
            Form {
                Picker("Cell language", selection: Binding(
                    get: { model.settings.interfaceLanguage },
                    set: { language in model.updateSettings { $0.interfaceLanguage = language } })) {
                    Text("Auto (Use System Language)").tag(InterfaceLanguage.automatic)
                    Text(verbatim: "English").tag(InterfaceLanguage.english)
                    Text(verbatim: "Español").tag(InterfaceLanguage.spanish)
                    Text(verbatim: "简体中文").tag(InterfaceLanguage.simplifiedChinese)
                }
                Picker("Add to Applications puts apps in", selection: Binding(
                    get: { model.settings.shortcutDestination },
                    set: { value in model.updateSettings { $0.shortcutDestination = value } })) {
                    ForEach(ShortcutDestination.allCases) { destination in Text(destination.displayName).tag(destination) }
                }
                if model.settings.shortcutDestination == .custom {
                    HStack {
                        Text(model.settings.customShortcutFolder ?? "Not chosen").foregroundStyle(.secondary)
                        Button("Choose…") {
                            if let url = Panels.chooseFiles(title: "Folder for app shortcuts", allowFolders: true, allowFiles: false).first {
                                model.updateSettings { $0.customShortcutFolder = url.path }
                            }
                        }
                    }
                }
                Toggle("Try another graphics engine when a game crashes on start", isOn: Binding(
                    get: { model.settings.autoFallback },
                    set: { value in model.updateSettings { $0.autoFallback = value } }))
                Toggle("Automatically switch audio output when headphones or speakers are plugged in", isOn: Binding(
                    get: { model.settings.autoSwitchAudioOutput },
                    set: { value in model.updateSettings { $0.autoSwitchAudioOutput = value } }))
                Toggle("Automatically record memory usage while games run", isOn: Binding(
                    get: { model.settings.autoRecordMemory },
                    set: { value in model.updateSettings { $0.autoRecordMemory = value } }))
                Toggle("Show hidden apps in the Library", isOn: Binding(
                    get: { model.settings.showHiddenApps },
                    set: { value in model.updateSettings { $0.showHiddenApps = value } }))
                LabeledContent("Data folder") {
                    Button("Show in Finder") { NSWorkspace.shared.open(CellPaths.root) }
                }
                LabeledContent("Setup") {
                    Button("Open Setup") {
                        model.selection = .setup
                        model.showMainWindow()
                    }
                }
            }
            .formStyle(.grouped)
    }
}

