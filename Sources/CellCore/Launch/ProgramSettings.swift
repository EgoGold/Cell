import Foundation

/// Per-program settings that apply however a program starts — from Cell, from Steam's window, or from a launcher.
///
/// Steam starts every game with its own Wine environment, so games started from its window all got Steam's graphics
/// engine: 32-bit games on D3DMetal (which only runs 64-bit programs) failed with "Failed to initialize graphics"
/// (Pony Island, Overcooked! 2, Beholder 2). Cell's helper library (Tools/dock-name) is in every Wine process; when a
/// program starts, it looks the program up in this table and sets its variables before Wine itself starts:
///
/// - `CELL_WINE_NTDLL`: load the matching graphics flavor of the same Wine build inside Steam's session.
/// - the graphics engine's settings (DXMT's frame limit, MetalFX) and the game's plugin and own variables.
///
/// File: `<container>/program-settings.tsv`, one line per program: `program.exe<TAB>NAME=value<TAB>…`.
public enum ProgramSettings {
    public static func fileURL(for container: Container) -> URL { container.directory.appendingPathComponent("program-settings.tsv") }

    static func compatibilityURL(for container: Container) -> URL { container.directory.appendingPathComponent("steam-compatibility.tsv") }

    /// The variable that tells the helper which program Cell started itself with all of this already set
    /// (its own launches use the matching engine directly, and fall back to others on a crash).
    public static let plannedProgramVariable = "CELL_PLANNED_PROGRAM"

    public struct Entry: Equatable, Sendable {
        public var program: String
        public var variables: [String: String]
    }

    static func text(for entries: [Entry]) -> String {
        entries.sorted { $0.program < $1.program }.map { entry in
            ([entry.program] + entry.variables.keys.sorted().map { "\($0)=\(entry.variables[$0]!)" })
                .map { $0.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
                .joined(separator: "\t") + "\n"
        }.joined()
    }

    /// Writes the table (only when it changed: programs read it as they start).
    public static func write(_ entries: [Entry], for container: Container) {
        let text = text(for: entries)
        let url = fileURL(for: container)
        if (try? String(contentsOf: url, encoding: .utf8)) == text { return }
        try? FileManager.default.createDirectory(at: container.directory, withIntermediateDirectories: true)
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Lower-case file name of a program path ("C:\\Games\\Game.exe" → "game.exe"), if it is a program.
    static func programName(_ path: String) -> String? {
        let name = path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init)?.lowercased() ?? ""
        return name.hasSuffix(".exe") ? name : nil
    }

    /// Lower-case file names of an app's programs (the one started and the one really analysed).
    public static func programs(of app: AppEntry) -> [String] {
        var names: [String] = []
        for path in [app.windowsPath, app.analysis?.analyzedExecutable].compactMap({ $0 }) {
            if let name = programName(path), name != "steam.exe", !names.contains(name) { names.append(name) }
        }
        // The EA launcher can select the DX9 executable instead of the one in Steam's manifest.
        if app.steamAppID == "1222670", names.contains(where: simsPrograms.contains) {
            for name in simsPrograms.sorted() where !names.contains(name) { names.append(name) }
        }
        return names
    }

    private static let simsPrograms: Set<String> = ["ts4_x64.exe", "ts4_dx9_x64.exe"]

    static func simsDisplayVariables(for app: AppEntry, container: Container, fixes: ResolvedFixes?, program: String) -> [String: String] {
        guard app.steamAppID == "1222670", simsPrograms.contains(program),
              app.settings.nativeResolution ?? fixes?.nativeResolution ?? container.settings.nativeGameResolution,
              app.settings.highResolution ?? fixes?.highResolution ?? container.settings.highResolution,
              let profile = WinePathMapper(prefix: container.prefixURL).userProfile else { return [:] }
        let options = profile.appendingPathComponent("Documents/Electronic Arts/The Sims 4/Options.ini")
        return ["CELL_SIMS_DISPLAY_OPTIONS": options.path]
    }

    static func gameHotkeyVariables(for app: AppEntry, program: String) -> [String: String] {
        ["CELL_GAME_FORCE_QUIT": app.isGame ? "1" : "0", "CELL_GAME_FORCE_QUIT_PROGRAM": program,
         "CELL_PAUSE_IN_BACKGROUND": app.isGame && app.settings.pauseInBackground ? "1" : "0"]
    }

    static func focusRecoveryVariables(for app: AppEntry, fixes: ResolvedFixes?, program: String) -> [String: String] {
        let recover = app.isGame && (app.settings.recoverInputOnFocus ?? fixes?.recoverInputOnFocus ?? true)
        return ["CELL_FOCUS_RECOVERY": recover ? "1" : "0", "CELL_FOCUS_RECOVERY_PROGRAM": program]
    }

    static func startsFullscreen(_ app: AppEntry, in container: Container, fixes: ResolvedFixes?) -> Bool {
        let arguments = (app.launchArguments + app.settings.extraArguments).map { $0.lowercased() }
        let windowed = arguments.contains { ["-windowed", "-window", "-sw", "-screen-fullscreen=0", "-window-mode=windowed"].contains($0) }
            || zip(arguments, arguments.dropFirst()).contains { flag, value in
                (flag == "-screen-fullscreen" && value == "0") || (flag == "-window-mode" && value == "windowed")
            }
        return app.isGame && !windowed && (app.settings.startFullscreen ?? fixes?.startFullscreen ?? container.settings.startGamesFullscreen)
    }

    static func fullscreenVariables(for app: AppEntry, in container: Container, fixes: ResolvedFixes?, program: String) -> [String: String] {
        ["CELL_START_FULLSCREEN": startsFullscreen(app, in: container, fixes: fixes) ? "1" : "0",
         "CELL_START_FULLSCREEN_PROGRAM": program]
    }
}

extension LaunchPlanner {
    /// The table for a container: what each of its games needs when it runs in the Wine engine Steam uses.
    public func programSettings(for container: Container, overrides: [UUID: GraphicsBackend] = [:]) -> [ProgramSettings.Entry] {
        programSettings(for: container, overrides: overrides, launchingWith: nil)
    }

    func programSettings(for container: Container, overrides: [UUID: GraphicsBackend], launchingWith: WineRuntime?) -> [ProgramSettings.Entry] {
        let state = services.library.state(for: container)
        let all = services.runtimes.runtimes.filter { $0.isAvailable(in: container.id) }
        let runningSteam = state.steamPID.flatMap { ProcessRunner.isAlive($0) ? state.steamRuntimeID : nil }
        let runtime = launchingWith
            ?? [runningSteam, state.activeRuntimeID, container.runtimeID].compactMap { id in all.first { $0.id == id } }.first
            ?? runtime(for: container)
        let apps = services.library.apps(in: container.id)
        let rockstarDXMT = RockstarLauncherDXMT.isPrepared && RockstarLauncherDXMT.applies(to: runtime, apps: apps)
        var entries: [ProgramSettings.Entry] = []
        for app in apps where app.kind == .steamGame || app.kind == .windowsExecutable {
            let programs = ProgramSettings.programs(of: app)
            guard !programs.isEmpty else { continue }
            let fixes = self.fixes(for: app, container: container)
            // Steam launches below the profile's minimum are intercepted before program settings are applied.
            let minimum = app.kind == .steamGame && app.settings.runtimeOverride == nil && overrides[app.id] == nil
                ? fixes.minimumWineVersion.map { LooseVersion($0) } : nil
            var variables: [String: String] = [:]
            if app.analysis != nil, let runtime,
               minimum.map({ LooseVersion(runtime.version) >= $0 }) ?? true,
               let decision = decision(for: app, container: container, fixes: fixes, forced: overrides[app.id], runtime: runtime) {
                let useRockstarRenderer = overrides[app.id] == nil
                    && RockstarLauncherDXVK.applies(to: app, fixes: fixes)
                    && (rockstarDXMT || RockstarLauncherDXVK.isPrepared)
                let useLocalDXVK = !useRockstarRenderer && (overrides[app.id] == nil || overrides[app.id] == .dxvk)
                    && SteamGameDXVK.selected(for: app, fixes: fixes, backend: decision.backend, runtime: runtime)
                    && SteamGameDXVK.modulesInstalled(for: app, in: container)
                let backend: GraphicsBackend
                if useRockstarRenderer {
                    backend = rockstarDXMT ? .dxmt : .dxvk
                    variables = rockstarDXMT ? RockstarLauncherDXMT.environment(settings: container.settings)
                        : RockstarLauncherDXVK.environment(settings: container.settings)
                } else {
                    backend = useLocalDXVK ? .dxvk : decision.backend
                    variables = WineEnvironment.backendEnvironment(settings: container.settings, backend: backend)
                    if !useLocalDXVK {
                        variables.merge(graphicsFlavorVariables(for: backend, runtime: runtime,
                            for32Bit: app.analysis?.architecture == .x86)) { _, new in new }
                    }
                    let overrides = dllOverrides(for: app, container: container, fixes: fixes, backend: backend)
                    variables["WINEDLLOVERRIDES"] = WineEnvironment.dllOverrideList(settings: container.settings, appOverrides: overrides)
                    for (key, value) in fixes.environment(for: backend) { variables[key] = value }
                    if useLocalDXVK { variables.merge(SteamGameDXVK.environment) { _, new in new } }
                    if app.steamAppID == "1066780", SteamGameDXVK.isPrepared,
                       fixes.plugins.contains(where: { $0.id == "dev.cell.game.transport-fever-2" }) {
                        variables.merge(SteamGameDXVK.vulkanEnvironment) { _, new in new }
                    }
                }
                for (key, value) in app.settings.environment { variables[key] = value }
                variables["CELL_GRAPHICS"] = backend.rawValue
                if backend == .d3dmetal, let game = HorizonCompatibility.profile(for: app, fixes: fixes) {
                    variables.merge(HorizonCompatibility.environment(game: game, in: container, runtime: runtime)) { _, gameValue in gameValue }
                    if HorizonCompatibility.supports(runtime), Horizon4Vulkan.selected(for: game, fixes: fixes),
                       Horizon4Vulkan.isPrepared(in: runtime) {
                        variables.merge(Horizon4Vulkan.environment(in: runtime, container: container)) { _, gameValue in gameValue }
                    }
                }
                if backend == .d3dmetal, app.steamAppID == "3240220",
                   fixes.plugins.contains(where: { $0.id == "dev.cell.game.grand-theft-auto-v-enhanced" }) {
                    // Rockstar creates the game inside Steam's existing Wine session. Swapping
                    // ntdll here can fault before the game's entry point. Select just the graphics DLLs.
                    variables.removeValue(forKey: "CELL_WINE_NTDLL")
                    variables.removeValue(forKey: "CELL_D3DMETAL_SHARED")
                    let flavor = services.runtimes.flavorKey(for: runtime, backend: .d3dmetal,
                        components: services.components)
                    if let component = services.components.components.first(where: { $0.id == flavor }) {
                        variables["WINEDLLPATH_PREPEND"] = component.libDirectory.appendingPathComponent("wine").path
                    }
                    variables["CX_GRAPHICS_BACKEND"] = "d3dmetal"
                    variables["CX_ACTIVE_GRAPHICS_BACKEND"] = "d3dmetal"
                    variables["HB_D3D12_REAL"] = ""
                    variables["HB_D3D12_TSSHIM"] = "0"
                    variables["CELL_MOLTENVK_OVERRIDE"] = ""
                }
            }
            for program in programs {
                var scoped = variables.merging(ProgramSettings.gameHotkeyVariables(for: app, program: program)) { _, new in new }
                WineEnvironment.applyVerticalSync(for: app, in: container,
                    backend: variables["CELL_GRAPHICS"].flatMap(GraphicsBackend.init(rawValue:)), program: program, to: &scoped)
                scoped.merge(ProgramSettings.focusRecoveryVariables(for: app, fixes: fixes, program: program)) { _, new in new }
                scoped.merge(ProgramSettings.fullscreenVariables(for: app, in: container, fixes: fixes, program: program)) { _, new in new }
                scoped.merge(ProgramSettings.simsDisplayVariables(for: app, container: container, fixes: fixes, program: program)) { _, new in new }
                scoped.merge(PluginKeyMappings.environment(fixes.keyMappings, program: program)) { _, new in new }
                entries.append(ProgramSettings.Entry(program: program, variables: scoped))
            }
        }
        // Route Steam's Chromium web helper through DXMT when available on the active Wine engine so
        // ANGLE D3D11 avoids D3DMetal popup swapchain corruption while keeping GPU compositing fast.
        if let runtime,
           services.runtimes.supportedBackends(for: runtime, components: services.components)[.dxmt] != nil {
            for program in ["steamwebhelper.exe", "steamwebhelper_real.exe"]
                where !entries.contains(where: { $0.program == program }) {
                var vars = WineEnvironment.backendEnvironment(settings: container.settings, backend: .dxmt)
                vars["CELL_GRAPHICS"] = GraphicsBackend.dxmt.rawValue
                vars.merge(graphicsFlavorVariables(for: .dxmt, runtime: runtime, for32Bit: false)) { _, new in new }
                entries.append(ProgramSettings.Entry(program: program, variables: vars))
            }
        }
        // Rockstar's launcher and sign-in browser need a renderer with Direct2D support.
        if rockstarDXMT || (RockstarLauncherDXVK.isPrepared && RockstarLauncherDXVK.isNeeded(in: container, apps: apps)) {
            for program in RockstarLauncherDXVK.programs
                where !entries.contains(where: { $0.program == program }) {
                var vars = rockstarDXMT ? RockstarLauncherDXMT.environment(settings: container.settings)
                    : RockstarLauncherDXVK.environment(settings: container.settings)
                if !rockstarDXMT, container.settings.verticalSyncForApps {
                    vars["CELL_DXVK_VSYNC"] = "1"
                    vars["CELL_DXVK_VSYNC_PROGRAM"] = program
                }
                entries.append(ProgramSettings.Entry(program: program, variables: vars))
            }
        }
        return entries
    }

    /// Steam spawns the publisher launcher itself. Route a launch back to Cell when Steam's Wine cannot run
    /// the game properly (too old, missing system GDI text, or missing its required graphics backend).
    func steamCompatibilityRows(for container: Container) -> [String] {
        let runtimes = services.runtimes.runtimes.filter { $0.isAvailable(in: container.id) }
        let mapper = WinePathMapper(prefix: container.prefixURL)
        var rows: [String] = []
        for app in services.library.apps(in: container.id) where app.kind == .steamGame {
            guard let appID = app.steamAppID, !appID.isEmpty, appID.utf8.allSatisfy({ (48...57).contains($0) }) else { continue }
            let fixes = fixes(for: app, container: container)
            guard app.settings.runtimeOverride == nil, fixes.keepRunningSteamClient != true else { continue }
            let minimum = fixes.minimumWineVersion
            let version = minimum.map { LooseVersion($0) }
            let horizon = HorizonCompatibility.profile(for: app, fixes: fixes)
            let needsSystemText = fixes.requiresSystemText == true
            let preferredEngineFamilies = fixes.enginePreference.filter { $0 != "newest" }
            let preferredChoice = engineChoice(for: app, container: container, fixes: fixes)

            func compatibilityOption(_ runtime: WineRuntime) -> EngineOption? {
                if let version, LooseVersion(runtime.version) < version { return nil }
                if needsSystemText && services.verifier.drawsText(runtime: runtime) == false { return nil }
                if !preferredEngineFamilies.isEmpty,
                   !preferredEngineFamilies.contains(where: { runtime.matches(family: $0) }) { return nil }
                guard let candidate = option(for: app, container: container, runtime: runtime, fixes: fixes),
                      app.settings.backendOverride != nil || !fixes.avoidBackends.contains(candidate.backend) else { return nil }
                return candidate
            }

            guard let preferred = preferredChoice?.runtime else { continue }
            // Incomplete engine checks cannot veto a profile that requires a newer Wine
            // or a particular engine family. The target still has to offer a usable backend.
            let target = compatibilityOption(preferred)
            guard horizon != nil || (target != nil && (target?.verified == true || needsSystemText
                || minimum != nil || !preferredEngineFamilies.isEmpty)) else { continue }

            let programs = Set(ProgramSettings.programs(of: app) + fixes.steamCompatibilityLaunchers.compactMap(ProgramSettings.programName))
            let folder = app.windowsPath.flatMap { mapper.unixURL(forWindowsPath: $0) }?
                .deletingLastPathComponent().resolvingSymlinksInPath().path ?? ""
            let needsPreparation = horizon.map { game in
                guard let folder = PathTemplateContext(container: container, app: app).gameDirectory else { return true }
                let provider = container.driveC.appendingPathComponent("windows/system32/\(game.forwardingDLL).dll")
                return !FileManager.default.fileExists(atPath: provider.path)
                    || (game == .five && !FileManager.default.fileExists(atPath: folder.appendingPathComponent("d3d12.dll").path))
                    || !runtimes.contains { HorizonCompatibility.isRendererPrepared(in: $0, for: game) }
            } ?? false
            for runtime in runtimes where runtime.id != preferred.id && (compatibilityOption(runtime) == nil || needsPreparation) {
                let requiredArg = minimum ?? ""
                for program in programs {
                    let fields = [runtime.id, appID, program, app.id.uuidString, folder, requiredArg]
                    if !fields.contains(where: { $0.contains("\t") || $0.contains("\n") }) { rows.append(fields.joined(separator: "\t")) }
                }
            }
        }
        return rows.sorted()
    }

    func writeSteamCompatibilityRoutes(for container: Container, helper: URL? = CellPaths.cliExecutable()) {
        guard let helper else { return }
        let path = ProgramSettings.compatibilityURL(for: container)
        let text = "#\(helper.path)\n" + steamCompatibilityRows(for: container).map { $0 + "\n" }.joined()
        if (try? String(contentsOf: path, encoding: .utf8)) != text { try? text.write(to: path, atomically: true, encoding: .utf8) }
    }

    /// Each flavor contains the same Wine build with its own graphics DLLs in Wine's builtin search path.
    func graphicsFlavorVariables(for backend: GraphicsBackend, runtime: WineRuntime, for32Bit: Bool) -> [String: String] {
        guard let root = try? services.runtimes.flavorRoot(for: runtime, backend: backend,
            components: services.components, for32Bit: for32Bit) else { return [:] }
        let ntdll = root.appendingPathComponent("lib/wine/x86_64-unix/ntdll.so")
        var variables = ["WINEDLLPATH_PREPEND": ""]
        if FileManager.default.isReadableFile(atPath: ntdll.path) {
            variables["CELL_WINE_NTDLL"] = ntdll.path
        }
        if backend == .d3dmetal {
            let external = root.appendingPathComponent("lib/external")
            let shared = external.appendingPathComponent("libd3dshared.dylib")
            if FileManager.default.isReadableFile(atPath: shared.path) {
                variables["CELL_D3DMETAL_SHARED"] = shared.path
                variables["D3DMETAL_FRAMEWORK_PATH"] = external.appendingPathComponent("D3DMetal.framework/D3DMetal").path
            }
        }
        return variables
    }

    /// The folder (Wine's `lib/wine` layout) with the graphics engine's own libraries, when it isn't the one the
    /// Wine engine itself comes with.
    func graphicsLibraries(for backend: GraphicsBackend, app: AppEntry, runtime: WineRuntime) -> URL? {
        guard backend.usesEngineOverlay, backend != runtime.baseBackend, let kind = backend.componentKind,
              let component = services.components.best(kind, for: runtime, for32Bit: app.analysis?.architecture == .x86) else { return nil }
        let folder = component.libDirectory.appendingPathComponent("wine", isDirectory: true)
        return FileManager.default.fileExists(atPath: folder.path) ? folder : nil
    }
}
