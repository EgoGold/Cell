import Foundation
import CryptoKit

/// Steam editions share the Wine app-package support and D3DMetal loader setup.
enum HorizonCompatibility {
    enum Game: String {
        case four = "1293830"
        case five = "1551360"

        var pluginID: String { "dev.cell.game.forza-horizon-\(self == .four ? "4" : "5")" }
        var forwardingDLL: String { self == .four ? "apd12" : "a5d12" }
        var minimumD3DMetal: LooseVersion { LooseVersion(self == .four ? "3.0" : "4.0") }
        var proxyDigest: String {
            self == .four ? "0fee06605a52f7105d782f23a17b68e6248b1044042145bd75fb8b53e21d9f96"
                : "66e07b1d2f871320f630f6171592055dfd10f3d3f9418e1cf0877d9057faa199"
        }
    }

    private static let upstreamHorizon5Proxy = "c5d48ab9de44e201fc1534a5d1d446055c5a0ecd066c85e1131702d9ad9115f7"
    private static let preloadingHorizon4Proxy = "a5b18f72f361e677b992bf9206a6921592768998ecf4ff372d7e5da5cc64a006"
    private static let previousHorizon4Proxy = "6e5b230a1fc42e31c5f12b13ee55160c08191692f879afa1db07c7163fdaa593"
    static let horizon5BrowserArguments = "--in-process-gpu --disable-gpu --disable-gpu-compositing --disable-features=CalculateNativeWinOcclusion --disable-blink-features=WebAuth"

    static func profile(for app: AppEntry, fixes: ResolvedFixes) -> Game? {
        guard app.kind == .steamGame, let id = app.steamAppID, let game = Game(rawValue: id),
              fixes.plugins.contains(where: { $0.id == game.pluginID }),
              app.settings.backendOverride == nil || app.settings.backendOverride == .d3dmetal else { return nil }
        return game
    }

    static func supports(_ runtime: WineRuntime) -> Bool {
        runtime.originDescription == Catalog.horizonWine.url.absoluteString
            || (runtime.id.hasPrefix("highball-r30-forza-") && runtime.originDescription ==
                "https://github.com/gauthierpiarrette/highball-engine/releases/tag/engine-wine-11.0-20261112T101620Z-gst-rpath-0030")
    }

    static func preparedSteamRuntime(in container: Container, services: CellServices) -> WineRuntime? {
        let games = services.library.apps(in: container.id).compactMap { app -> Game? in
            guard Game(rawValue: app.steamAppID ?? "") != nil else { return nil }
            return profile(for: app, fixes: services.planner.fixes(for: app, container: container))
        }
        guard !games.isEmpty else { return nil }
        return services.runtimes.runtimes.first { runtime in
            runtime.isAvailable(in: container.id) && supports(runtime)
                && games.contains { isRendererPrepared(in: runtime, for: $0) }
        }
    }

    private static func graphics(in runtime: WineRuntime, services: CellServices, game: Game) -> URL? {
        let components = services.components.components.filter { $0.kind == .d3dmetal && $0.isCompatible(with: runtime) }
        let installed = components.map { ($0.version, $0.libDirectory) }
        let bundled = runtime.bundled(.d3dmetal).map { [($0.version ?? "", runtime.wineRoot.appendingPathComponent("lib"))] } ?? []
        let candidates = (bundled + installed).filter { LooseVersion($0.0) >= game.minimumD3DMetal }
        let ordered = candidates.sorted {
            let lhs = LooseVersion($0.0), rhs = LooseVersion($1.0)
            return game == .four ? lhs < rhs : lhs > rhs
        }
        return ordered.first?.1
    }

    static func overlay(in runtime: WineRuntime, for game: Game) -> URL {
        runtime.directory.appendingPathComponent("Horizon/\(game.rawValue)")
    }

    /// Materialize the renderer before planning, so both Steam and Cell resolve the same game environment.
    static func prepareDependencies(for app: AppEntry, in container: Container, services: CellServices,
                                    status: Launcher.StatusHandler?) async throws {
        let fixes = services.planner.fixes(for: app, container: container)
        guard let game = profile(for: app, fixes: fixes) else { return }
        var selected = services.runtimes.runtimes.first { supports($0) && $0.isAvailable(in: container.id) }
        if let override = app.settings.runtimeOverride {
            guard let installed = services.runtimes.runtime(id: override), supports(installed), installed.isAvailable(in: container.id) else {
                throw LaunchError.unsupported(app.name, "Switch this game’s Wine engine setting to Automatic to use the Horizon repair.")
            }
            selected = installed
        }
        if selected == nil,
           var previous = services.runtimes.runtimes.first(where: {
               supports($0) && $0.containerScope.map { services.library.container(id: $0) == nil } == true
           }) {
            previous.containerScope = container.id
            try JSONStore.save(previous, to: previous.metadataURL)
            services.runtimes.reload()
            selected = previous
        }
        if selected == nil && !services.components.components.contains(where: {
            $0.kind == .d3dmetal && LooseVersion($0.version) >= game.minimumD3DMetal
        }) {
            throw missingToolkit(app, game: game)
        }
        let runtime: WineRuntime
        if let selected { runtime = selected } else {
            runtime = try await services.runtimes.install(Catalog.horizonWine, status: status)
        }
        guard let source = graphics(in: runtime, services: services, game: game) else { throw missingToolkit(app, game: game) }
        let target = overlay(in: runtime, for: game)
        try await prepareD3DMetal(at: target, source: source, runtime: runtime, game: game, title: app.name, status: status)
        try Horizon5AddressWait.prepare(in: runtime)
        if Horizon4Vulkan.selected(for: game, fixes: fixes) {
            do {
                try await Horizon4Vulkan.prepare(in: runtime, proxy: target.appendingPathComponent("wine/x86_64-windows/d3d12.dll"),
                                                 status: status)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                status?("Using D3DMetal for this launch. The Vulkan renderer could not be prepared.")
            }
        }
    }

    private static func prepareD3DMetal(at target: URL, source: URL, runtime: WineRuntime, game: Game,
                                        title: String, status: Launcher.StatusHandler?) async throws {
        let proxyFile = target.appendingPathComponent("wine/x86_64-windows/d3d12.dll")
        let provider = source.appendingPathComponent("wine/x86_64-windows/d3d12.dll")
        let providerDigest = "3:" + (try FileOps.sha256(of: provider))
        let marker = target.appendingPathComponent("provider.sha256")
        if (try? String(contentsOf: marker, encoding: .utf8)) == providerDigest,
           (try? FileOps.sha256(of: proxyFile)) == game.proxyDigest { return }
        status?("Preparing \(title)’s Direct3D 12 repair…")
        let cached = runtime.directory.appendingPathComponent("ForzaRenderer/wine/x86_64-windows/d3d12.dll")
        let proxy: Data
        if let existing = try? Data(contentsOf: proxyFile), digest(existing) == game.proxyDigest {
            proxy = existing
        } else if game == .four, let existing = [proxyFile, cached].compactMap({ try? Data(contentsOf: $0) })
            .first(where: { [previousHorizon4Proxy, preloadingHorizon4Proxy].contains(digest($0)) }) {
            proxy = try prepareForwardingProxy(existing, for: game)
        } else if game == .five, let existing = try? Data(contentsOf: proxyFile), digest(existing) == upstreamHorizon5Proxy {
            proxy = try prepareForwardingProxy(existing, for: game)
        } else {
            proxy = try await downloadProxy(for: game, title: title)
        }
        try withFileLock(target) {
            try FileOps.overlay(source.appendingPathComponent("external"), onto: target.appendingPathComponent("external"))
            let windows = target.appendingPathComponent("wine/x86_64-windows")
            let unix = target.appendingPathComponent("wine/x86_64-unix")
            try FileManager.default.createDirectory(at: unix, withIntermediateDirectories: true)
            let graphics = ["atidxx64", "d3d10", "d3d10core", "d3d11", "d3d12", "d3d12core", "dxgi", "nvapi64", "nvngx", "nvngx-on-metalfx"]
            for name in graphics {
                for (arch, ext, destination) in [("x86_64-windows", "dll", windows), ("x86_64-unix", "so", unix)] {
                    let filename = "\(name).\(ext)"
                    let file = source.appendingPathComponent("wine/\(arch)/\(filename)")
                    if FileManager.default.fileExists(atPath: file.path) {
                        try FileOps.cloneItem(at: file, to: destination.appendingPathComponent(filename))
                    }
                }
            }
            if game == .five {
                // D3DMetal 4 ships this module under its MetalFX name. Use that copy for the NVNGX
                // name the game imports, including when an older overlay still has a D3DMetal 3 copy.
                for (arch, ext, destination) in [("x86_64-windows", "dll", windows), ("x86_64-unix", "so", unix)] {
                    let module = source.appendingPathComponent("wine/\(arch)/nvngx-on-metalfx.\(ext)")
                    if FileManager.default.fileExists(atPath: module.path) {
                        try FileOps.cloneItem(at: module, to: destination.appendingPathComponent("nvngx.\(ext)"))
                    }
                }
            }
            let library = try forwardingLibrary(Data(contentsOf: provider), name: game.forwardingDLL)
            try library.write(to: windows.appendingPathComponent("\(game.forwardingDLL).dll"), options: .atomic)
            let alias = unix.appendingPathComponent("\(game.forwardingDLL).so")
            if FileOps.isSymlink(alias) { try FileManager.default.removeItem(at: alias) }
            try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: "../../external/libd3dshared.dylib")
            try proxy.write(to: proxyFile, options: .atomic)
            try providerDigest.write(to: marker, atomically: true, encoding: .utf8)
        }
    }

    private static func missingToolkit(_ app: AppEntry, game: Game) -> LaunchError {
        let version = game == .four ? "3 or later" : "4 or later"
        return .unsupported(app.name, "Import D3DMetal \(version) from Apple’s Game Porting Toolkit in Setup to apply this Horizon repair.")
    }

    static func recommendedD3DMetalBudgetsMB(physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory) -> (vramMB: Int, sharedMB: Int) {
        let mib = Int(physicalMemoryBytes / (1024 * 1024))
        if mib <= 16_384 { return (3072, 1536) }
        if mib <= 24_576 { return (5120, 2560) }
        if mib <= 32_768 { return (7168, 3584) }
        return (min(16_384, max(8192, (mib * 45) / 100)), min(8192, max(4096, (mib * 25) / 100)))
    }

    static func environment(game: Game, in container: Container, runtime: WineRuntime) -> [String: String] {
        guard supports(runtime) else { return [:] }
        let renderer = overlay(in: runtime, for: game)
        guard FileManager.default.fileExists(atPath: renderer.appendingPathComponent("provider.sha256").path) else { return [:] }
        var environment = [
            "WINEDLLPATH_PREPEND": renderer.appendingPathComponent("wine").path,
            "HB_D3D12_REAL": "\(game.forwardingDLL).dll"
        ]
        if game == .five {
            // D3DMetal 4's Unix loader would otherwise resolve the engine's bundled D3DMetal 3 framework.
            environment["D3DMETAL_FRAMEWORK_PATH"] = renderer.appendingPathComponent("external/D3DMetal.framework/D3DMetal").path
            environment["CELL_D3DMETAL_HDR"] = "auto"
            environment["D3DM_FLUSH_POS_INF_TO_NAN"] = "0"
            environment["D3DM_SUPPORT_DXR"] = "0"
            // Horizon 5 frequently recreates multi-channel spatial streams, triggering heavy AudioDSP/IRDataLoader loads every few seconds.
            // Disable AUSpatialMixer and fold 7.1/7.1.4 audio beds down to stereo so center/LFE/surround engine audio is preserved on 2-channel outputs.
            environment["HB_SPATIAL"] = "0"
            environment["CELL_AUDIO_DOWNMIX"] = "1"
            // Apple Silicon Metal (macOS 26/27) overlaps mip storage on one-block-wide placement sparse BC textures,
            // causing ForzaTech destructible props and cactuses sampling 4x4 default sparse BC textures to render black.
            environment["CELL_D3DMETAL_SPARSE_SMALL_BC_FIX"] = "1"
            let budgets = recommendedD3DMetalBudgetsMB()
            environment["CELL_D3DMETAL_VRAM_BUDGET_MB"] = "\(budgets.vramMB)"
            environment["CELL_D3DMETAL_SHARED_BUDGET_MB"] = "\(budgets.sharedMB)"
            // The bundled Edge works with software compositing once its DPI context is left alone.
            // This also keeps its GPU subprocess from competing with the game's D3DMetal device.
            environment["WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS"] = horizon5BrowserArguments
            if let loader = Horizon5AddressWait.loader(in: runtime) {
                environment["WINELOADER"] = loader.path
                environment["WINESERVER"] = WineCommands.wineserver(runtime: runtime).path
            }
        }
        var dlls = container.settings.dllOverrides
        dlls["winemenubuilder.exe"] = "d"
        if game == .five {
            dlls["d3d12"] = "n,b"
            dlls["gameoverlayrenderer64"] = "d"
            dlls["gameoverlayrenderer"] = "d"
        }
        if game == .four { dlls["targethardwareprofiler"] = "d" }
        environment["WINEDLLOVERRIDES"] = dlls.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: ";")
        addSteamDLLSearchPath(in: container, to: &environment)
        if game == .four {
            environment["D3DM_ENABLE_METALFX"] = "0"
            environment["D3DM_MTL4"] = "0"
            environment["HB_TSSHIM_FIX_DRIFT_ZONE"] = "1"
            environment["HB_TSSHIM_FIX_WORLD_ENTRY"] = "1"
        }
        return environment
    }

    static func addSteamDLLSearchPath(in container: Container, to environment: inout [String: String]) {
        guard let executable = SteamIntegration.steamWindowsPath(in: container),
              let separator = executable.lastIndex(of: "\\") else { return }
        let directory = String(executable[..<separator])
        let existing = environment["WINEPATH", default: ""].split(separator: ";").map(String.init)
        environment["WINEPATH"] = ([directory] + existing.filter { $0.caseInsensitiveCompare(directory) != .orderedSame })
            .joined(separator: ";")
    }

    static func prepareGame(_ plan: LaunchPlan) throws {
        guard let game = profile(for: plan.app, fixes: plan.fixes), supports(plan.runtime), plan.decision.backend == .d3dmetal else { return }
        let windows = overlay(in: plan.runtime, for: game).appendingPathComponent("wine/x86_64-windows")
        guard let directory = PathTemplateContext(container: plan.container, app: plan.app).gameDirectory,
              FileOps.isDirectory(directory) else { throw LaunchError.missingExecutable(plan.app.name) }
        // Distinct forwarding DLL names let the two titles use different D3DMetal versions in the same prefix.
        try withFileLock(plan.container.directory.appendingPathComponent("horizon-\(game.rawValue)")) {
            let system32 = plan.container.driveC.appendingPathComponent("windows/system32")
            let name = "\(game.forwardingDLL).dll"
            let providerMarker = plan.container.directory.appendingPathComponent("horizon-\(game.rawValue)-system-provider.sha256")
            try installDLL(windows.appendingPathComponent(name), at: system32.appendingPathComponent(name),
                           marker: providerMarker, title: plan.app.name)
            if game == .four, Horizon4Vulkan.selected(for: game, fixes: plan.fixes),
               Horizon4Vulkan.isPrepared(in: plan.runtime) {
                try installHorizon4Vulkan(in: plan.container, runtime: plan.runtime, title: plan.app.name)
            }
            if game == .five {
                let marker = plan.container.directory.appendingPathComponent("horizon-\(game.rawValue)-proxy.sha256")
                try installDLL(windows.appendingPathComponent("d3d12.dll"), at: directory.appendingPathComponent("d3d12.dll"),
                               marker: marker, title: plan.app.name)
            }
            if game == .four { try repairXboxSignIn(at: directory, backupIn: plan.container.directory) }
        }
    }

    /// Upgrade already installed renderers before refreshing the settings Steam's children read.
    static func refreshInstalledHorizon4Vulkan(in container: Container, services: CellServices) {
        guard container.isInitialized,
              let app = services.library.apps(in: container.id).first(where: { $0.steamAppID == Game.four.rawValue }) else { return }
        let fixes = services.planner.fixes(for: app, container: container)
        guard profile(for: app, fixes: fixes) == .four, Horizon4Vulkan.selected(for: .four, fixes: fixes) else { return }
        for runtime in services.runtimes.runtimes where supports(runtime) && runtime.isAvailable(in: container.id)
            && Horizon4Vulkan.isPrepared(in: runtime) {
            try? withFileLock(container.directory.appendingPathComponent("horizon-\(Game.four.rawValue)")) {
                try installHorizon4Vulkan(in: container, runtime: runtime, title: app.name)
            }
        }
    }

    private static func installHorizon4Vulkan(in container: Container, runtime: WineRuntime, title: String) throws {
        let name = "avk12.dll"
        let renderer = Horizon4Vulkan.directory(in: runtime)
        let system32 = container.driveC.appendingPathComponent("windows/system32")
        let marker = container.directory.appendingPathComponent("horizon-\(Game.four.rawValue)-vulkan-provider.sha256")
        try installDLL(renderer.appendingPathComponent(name), at: system32.appendingPathComponent(name), marker: marker, title: title)
        try Horizon4Vulkan.prepareSteamProxy(in: runtime)
    }

    static func isRendererPrepared(in runtime: WineRuntime, for game: Game) -> Bool {
        guard supports(runtime) else { return false }
        let renderer = overlay(in: runtime, for: game)
        guard FileManager.default.fileExists(atPath: renderer.appendingPathComponent("provider.sha256").path) else { return false }
        // An existing FH4 installation may have the previous proxy even though the provider is current.
        return game == .five || (try? FileOps.sha256(of: renderer.appendingPathComponent("wine/x86_64-windows/d3d12.dll"))) == game.proxyDigest
    }

    static func installDLL(_ source: URL, at target: URL, marker: URL, title: String) throws {
        let version = try FileOps.sha256(of: source)
        let installed = try? FileOps.sha256(of: target)
        if installed == version {
            if (try? String(contentsOf: marker, encoding: .utf8)) != version {
                try version.write(to: marker, atomically: true, encoding: .utf8)
            }
            return
        }
        let previous = try? String(contentsOf: marker, encoding: .utf8)
        if FileManager.default.fileExists(atPath: target.path), installed == nil || installed != previous {
            throw LaunchError.unsupported(title, "This game already has a \(target.lastPathComponent) from another repair. Move it out of the game folder before applying Cell’s repair.")
        }
        try Data(contentsOf: source).write(to: target, options: .atomic)
        try version.write(to: marker, atomically: true, encoding: .utf8)
    }

    static func forwardingLibrary(_ original: Data, name: String) throws -> Data {
        // Use the module name in the export table so the aliased PE can load the correspondingly named Unix library.
        let signature = Data("\0d3d12.dll\0D3D12".utf8)
        guard name.utf8.count == 5, let match = original.range(of: signature) else {
            throw RuntimeError.incompatible("This version of Apple’s D3DMetal cannot be prepared for the Horizon renderer.")
        }
        var copy = original
        copy.replaceSubrange(match.lowerBound + 1..<match.lowerBound + 6, with: name.utf8)
        return copy
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func bytes(_ hex: String) -> Data {
        var data = Data()
        var start = hex.startIndex
        while start != hex.endIndex {
            let end = hex.index(start, offsetBy: 2)
            data.append(UInt8(hex[start..<end], radix: 16)!)
            start = end
        }
        return data
    }

    private static func repairXboxSignIn(at directory: URL, backupIn container: URL) throws {
        let library = directory.appendingPathComponent("libcef.dll")
        let originalHash = "5e6e9242c02d42eef5feac69f17e7d50437bf61541856d5605cabcaa9956427b"
        let previousRepairedHash = "9c69700966103ce484990e478c14e578908a625ec7359e625fc1cdfe0547591f"
        let repairedHash = "e490739a635c812b7f2e10fcd70551a519db5a079cb0330103ba513ddb5c5155"
        let current = try FileOps.sha256(of: library)
        if current == repairedHash { return }
        guard current == originalHash || current == previousRepairedHash else {
            throw LaunchError.unsupported("Forza Horizon 4", "Cell’s Xbox sign-in repair requires Horizon 4 Steam build 12772551. This copy’s libcef.dll is different.")
        }
        var data = try Data(contentsOf: library)
        // Upstream reproduction for Steam build 12772551: Rosetta TEB / cleared V8 weak handle + disable WebAuth
        // (RuntimeEnabledFeaturesBase::SetWebAuthEnabled, features::kWebAuth, is_web_auth_enabled_) so Microsoft
        // sign-in offers password/code login instead of stalling on a Windows Hello passkey prompt under Wine.
        let edits = [
            (0x188, "39"), (0x2823, "31c090"), (0x161b32e, "e9ed801e059090909090"),
            (0x28bd195, "30000000488b4008c3cccc4883ec28e8e7ffffff90909090"),
            (0x28bd21a, "e871ffffff4889c6488b44242890"),
            (0x6803420, "41f6c7010f840181e1fa4183ff030f84f780e1fae9ff7ee1fa"),
            (0x3a2e820, "c3909090909090"),
            (0x68168a8, "00000000"),
            (0x7869075, "00")
        ]
        for (offset, hex) in edits {
            let replacement = bytes(hex)
            data.replaceSubrange(offset..<offset + replacement.count, with: replacement)
        }
        guard digest(data) == repairedHash else { throw CocoaError(.fileWriteUnknown) }
        if current == originalHash {
            let backup = container.appendingPathComponent("HorizonBackups/\(originalHash)/libcef.dll")
            if (try? FileOps.sha256(of: backup)) != originalHash { try FileOps.cloneItem(at: library, to: backup) }
        }
        try data.write(to: library, options: .atomic)
    }

    private static func downloadProxy(for game: Game, title: String) async throws -> Data {
        let source: URL
        let sha: String
        switch game {
        case .four:
            source = URL(string: "https://raw.githubusercontent.com/whyAm-i/Forza-Horizon-4-patches-for-mac/626b1c72e90b7dfd71646423f31aab1f45374f9c/working-patches/02-rendering/bottle/d3d12.dll")!
            sha = "833b964203e1e157a162852863656e0e4934ef10a3659d3047ebd0422b529f66"
        case .five:
            source = URL(string: "https://github.com/Andytizer/fh5-crossover-steam-fix/releases/download/v1.0.1/fh5-crossover-steam-fix-1.0.1.zip")!
            sha = "de0ba6fee3184c6fcb6480206ffd5c3ba3a493c6b1750d1e12a8ba72ed8a2274"
        }
        let scratch = try CellPaths.makeScratchDirectory(prefix: "horizon")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let download = scratch.appendingPathComponent(source.lastPathComponent)
        _ = try await Downloader.download(source, to: download, title: "\(title) compatibility", sha256: sha)
        var data: Data
        if game == .five {
            try FileOps.extractArchive(download, to: scratch)
            let original = try Data(contentsOf: scratch.appendingPathComponent("fh5-crossover-steam-fix-1.0.1/upstream/d3d12.dll"))
            data = original
        } else {
            data = try Data(contentsOf: download)
            preloadSteamAndMedia(in: &data)
        }
        return try prepareForwardingProxy(data, for: game)
    }

    private static func prepareForwardingProxy(_ original: Data, for game: Game) throws -> Data {
        var result = original
        let inputDigest = digest(original)
        // Steam constructs the game's Windows environment before Cell's macOS helper sets its Unix
        // variables. Give the shim a working fallback when HB_D3D12_REAL is absent on the Windows side.
        if game == .five || inputDigest != previousHorizon4Proxy {
            let signature = Data("d3d12_d3dmetal.dll\0".utf8.flatMap { [$0, 0] })
            let filename = "\(game.forwardingDLL).dll\0"
            var replacement = Data(filename.utf8.flatMap { [$0, 0] })
            let sourceDigest = game == .four ? preloadingHorizon4Proxy : upstreamHorizon5Proxy
            guard inputDigest == sourceDigest, let range = original.range(of: signature) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            replacement.append(Data(repeating: 0, count: range.count - replacement.count))
            result.replaceSubrange(range, with: replacement)
        }
        if game == .four {
            // V3 DllMain stores whether to resolve APPEND_ALIGNED_ELEMENT explicitly. Default to on
            // inside the Windows shim. An explicit HB_TSSHIM_EXPLICIT_INPUT_OFFSETS=0 still opts out.
            let originalCheck = bytes("83f8010f94c080bc24c0010000310f94c120c10fb6c1")
            let range = 0x154d..<0x154d + originalCheck.count
            guard result[range].elementsEqual(originalCheck) else { throw CocoaError(.fileReadCorruptFile) }
            result.replaceSubrange(range, with: bytes("31c9ffc183f801750b80bc24c0010000300f95c189c8"))
        }
        guard digest(result) == game.proxyDigest else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }

    private static func preloadSteamAndMedia(in data: inout Data) {
        // Add the imports from FH4’s working reproduction. Both the original proxy and the resulting PE are checked.
        for (offset, hex) in [
            (0x7e, "0e"), (0x99, "0a"), (0xc9, "60"), (0x108, "00507c041801"),
            (0x388, "2e6668696d700000d902000000507c0400040000006a03"), (0x3ac, "400000c0")
        ] {
            let replacement = bytes(hex)
            data.replaceSubrange(offset..<offset + replacement.count, with: replacement)
        }
        let imports = bytes("""
        684a0200000000000000000042530200b04c0200b84a0200000000000000000062530200004d0200f04a0200000000000000000083530200384d0200104b02000000000000000000a5530200584d0200304b02000000000000000000c4530200784d0200504b02000000000000000000e6530200984d0200684b0200000000000000000008540200b04d020018517c0400000000000000004a517c0428517c0460517c040000000000000000a0517c0470517c04b8517c040000000000000000e8517c04c8517c04f8517c04000000000000000036527c0408527c0448527c04000000000000000082527c0458527c0490527c040000000000000000cc527c04a0527c04000000000000000000000000000000000000000038517c0400000000000000000000000038517c040000000000000000000000000000437265617465496e7465726661636500737465616d636c69656e7436342e646c6c000000000080517c0400000000000000000000000080517c040000000000000000000000000000574943437265617465496d6167696e67466163746f72795f50726f78790077696e646f7773636f646563732e646c6c00000000000000d8517c04000000000000000000000000d8517c04000000000000000000000000000058417564696f324372656174650078617564696f325f392e646c6c00000018527c0400000000000000000000000018527c0400000000000000000000000000004163746976617465417564696f496e746572666163654173796e63006d6d6465766170692e646c6c00000000000068527c0400000000000000000000000068527c040000000000000000000000000000436c6f736553736c506572666f726d616e63654461746100736368616e6e656c2e646c6c0000b0527c04000000000000000000000000b0527c040000000000000000000000000000437279707452657472696576654f626a656374427955726c570063727970746e65742e646c6c
        """)
        data.append(imports)
        data.append(Data(repeating: 0, count: 1024 - imports.count))
    }
}
