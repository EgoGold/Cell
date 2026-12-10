import Foundation

/// Highball's DXMT build provides the Direct2D context switching Rockstar's launcher uses.
enum RockstarLauncherDXMT {
    private static let modules = ["d3d10core", "d3d11", "dxgi", "winemetal"]
    private static let archiveURL = URL(string: "https://github.com/gauthierpiarrette/highball-engine/releases/download/dxmt-highball-20260930T161516Z-a444716/dxmt-highball-20260930T161516Z-a444716.tar.gz")!

    static var overlay: URL {
        CellPaths.root.appendingPathComponent("Support/Rockstar-DXMT-a444716", isDirectory: true)
    }

    private static var requiredFiles: [String] {
        modules.map { "x86_64-windows/\($0).dll" } + ["x86_64-unix/winemetal.so"]
    }

    static func applies(to runtime: WineRuntime?, apps: [AppEntry]) -> Bool {
        guard let runtime, LooseVersion(runtime.version) >= LooseVersion("11.0"),
              let source = URL(string: runtime.originDescription), source.host == "github.com",
              source.path.hasPrefix("/gauthierpiarrette/highball-engine/releases/tag/engine-wine-11.0-") else { return false }
        return apps.contains { $0.steamAppID == "3240220" }
    }

    static var isPrepared: Bool {
        requiredFiles.allSatisfy { FileManager.default.fileExists(atPath: overlay.appendingPathComponent($0).path) }
    }

    static func prepare(status: Launcher.StatusHandler?) async throws {
        guard !isPrepared else { return }
        status?("Preparing Rockstar Games Launcher’s DXMT renderer…")
        let scratch = try CellPaths.makeScratchDirectory(prefix: "rockstar-dxmt")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: scratch) }
        let archive = scratch.appendingPathComponent(archiveURL.lastPathComponent)
        _ = try await Downloader.download(archiveURL, to: archive, title: "Rockstar Games Launcher DXMT",
            sha256: "96feaf5d98d3c6cdc3edea9503e2891d435df8d5bfdf7d3f6998a56ec62bbd58", expectedSize: 18_923_969)
        try ProcessRunner.runChecked(URL(fileURLWithPath: "/usr/bin/tar"),
            arguments: ["-xf", archive.path, "-C", scratch.path] + requiredFiles.map { "highball/" + $0 })

        try fm.createDirectory(at: overlay.deletingLastPathComponent(), withIntermediateDirectories: true)
        try withFileLock(overlay) {
            guard !isPrepared else { return }
            if fm.fileExists(atPath: overlay.path) { try fm.removeItem(at: overlay) }
            try fm.moveItem(at: scratch.appendingPathComponent("highball"), to: overlay)
        }
    }

    static func environment(settings: ContainerSettings) -> [String: String] {
        var variables = WineEnvironment.backendEnvironment(settings: settings, backend: .dxmt)
        let overrides = Dictionary(uniqueKeysWithValues: modules.map { ($0, "b") })
        variables["WINEDLLOVERRIDES"] = WineEnvironment.dllOverrideList(settings: settings, appOverrides: overrides)
        variables["WINEDLLPATH_PREPEND"] = overlay.path
        variables["CELL_GRAPHICS"] = GraphicsBackend.dxmt.rawValue
        variables["CX_GRAPHICS_BACKEND"] = GraphicsBackend.dxmt.rawValue
        variables["CX_ACTIVE_GRAPHICS_BACKEND"] = GraphicsBackend.dxmt.rawValue
        variables["DXMT_ALLOW_CROSS_PROCESS_SWAPCHAIN"] = "1"
        return variables
    }
}
