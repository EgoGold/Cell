import Foundation

/// App-local Direct3D 11 on the Wine session already running Steam.
enum SteamGameDXVK {
    private static let modules = ["d3d11", "dxgi"]
    private static var renderer: URL { CellPaths.root.appendingPathComponent("Support/Ranch-DXVK-6.0") }

    static func selected(for app: AppEntry, fixes: ResolvedFixes, backend: GraphicsBackend, runtime: WineRuntime) -> Bool {
        guard app.kind == .steamGame, app.settings.backendOverride == nil,
              ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27,
              LooseVersion(runtime.version) >= LooseVersion("11") else { return false }
        switch app.steamAppID {
        case "1119730":
            return fixes.plugins.contains { $0.id == "dev.cell.game.ranch-simulator" }
        case "2707070":
            return backend != .d3dmetal && fixes.plugins.contains { $0.id == "dev.cell.game.subwaysim-2" }
        default:
            return false
        }
    }

    static var isPrepared: Bool {
        let required = modules.map { $0 + ".dll" } + Horizon4Vulkan.nativeReleaseFiles + ["LICENSE.dxvk"]
        return required.allSatisfy { FileManager.default.fileExists(atPath: renderer.appendingPathComponent($0).path) }
    }

    static func prepare(runtimes: [WineRuntime], status: Launcher.StatusHandler?) async throws {
        guard !isPrepared else { return }
        status?("Preparing the Direct3D 11 renderer…")
        let scratch = try CellPaths.makeScratchDirectory(prefix: "ranch-dxvk")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: scratch) }
        let staging = scratch.appendingPathComponent("renderer")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let installed = runtimes.first(where: Horizon4Vulkan.isPrepared).map(Horizon4Vulkan.directory)
        let windows: URL, native: URL, licenses: URL
        if let installed {
            windows = installed.appendingPathComponent("wine/x86_64-windows")
            native = installed
            licenses = installed
        } else {
            (windows, native, licenses) = try await Horizon4Vulkan.extractRelease(
                in: scratch, dllNames: modules, title: "Direct3D 11")
        }
        for module in modules {
            let name = module + ".dll"
            let input = try Data(contentsOf: windows.appendingPathComponent(name))
            let output = installed == nil ? input : try Horizon4Vulkan.nativeModule(input)
            try output.write(to: staging.appendingPathComponent(name))
        }
        for name in Horizon4Vulkan.nativeReleaseFiles {
            try FileOps.cloneItem(at: native.appendingPathComponent(name), to: staging.appendingPathComponent(name))
        }
        try FileOps.cloneItem(at: licenses.appendingPathComponent("LICENSE.dxvk"), to: staging.appendingPathComponent("LICENSE.dxvk"))
        try fm.createDirectory(at: renderer.deletingLastPathComponent(), withIntermediateDirectories: true)
        try withFileLock(renderer) {
            guard !isPrepared else { return }
            if fm.fileExists(atPath: renderer.path) { try fm.removeItem(at: renderer) }
            try fm.moveItem(at: staging, to: renderer)
        }
    }

    private static func shippingDirectory(for app: AppEntry, in container: Container) -> URL? {
        let mapper = WinePathMapper(prefix: container.prefixURL)
        guard let root = app.windowsPath.flatMap(mapper.unixURL(forWindowsPath:))?.deletingLastPathComponent(),
              let path = app.analysis?.analyzedExecutable else { return nil }
        let file = path.hasPrefix("/") ? URL(fileURLWithPath: path) : mapper.unixURL(forWindowsPath: path)
        guard let file, FileOps.isContained(file, in: root), FileManager.default.fileExists(atPath: file.path) else { return nil }
        return file.deletingLastPathComponent()
    }

    static func modulesInstalled(for app: AppEntry, in container: Container) -> Bool {
        guard isPrepared, let directory = shippingDirectory(for: app, in: container) else { return false }
        return modules.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0 + ".dll").path)
                && FileManager.default.fileExists(atPath: marker(for: $0, app: app, container: container).path)
        }
    }

    static func installModules(for app: AppEntry, in container: Container) throws {
        guard let directory = shippingDirectory(for: app, in: container) else { throw LaunchError.missingExecutable(app.name) }
        for name in modules {
            let dll = name + ".dll"
            try HorizonCompatibility.installDLL(renderer.appendingPathComponent(dll),
                at: directory.appendingPathComponent(dll), marker: marker(for: name, app: app, container: container), title: app.name)
        }
    }

    private static func marker(for name: String, app: AppEntry, container: Container) -> URL {
        let key = app.steamAppID == "1119730" ? "ranch" : app.id.uuidString
        return container.directory.appendingPathComponent("\(key)-\(name).sha256")
    }

    static var vulkanEnvironment: [String: String] {
        let library = renderer.appendingPathComponent("libMoltenVK.dylib").path
        return ["CELL_MOLTENVK_PATH": library, "CX_LIBVULKAN": library,
         "VK_DRIVER_FILES": renderer.appendingPathComponent("MoltenVK_icd.json").path,
         "VK_ICD_FILENAMES": renderer.appendingPathComponent("MoltenVK_icd.json").path,
         "MVK_CONFIG_BINARY_ARCHIVE": "0", "MVK_CONFIG_USE_COMMAND_POOLING": "0"]
    }

    static var environment: [String: String] {
        vulkanEnvironment.merging(["CELL_VULKAN_GPU": "apple", "CELL_UNREAL_RHI": "dx11"]) { _, value in value }
    }
}
