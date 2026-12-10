import CoreAudio
import Foundation

/// A snapshot of an audio device's output capabilities and physical connection state.
public struct AudioOutputDevice: Equatable, Hashable, Sendable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String
    public let transportType: UInt32
    public let outputChannels: Int
    public let isAlive: Bool
    public let hasJackProperty: Bool
    public let isJackConnected: Bool
    public let dataSource: UInt32?

    public init(id: AudioDeviceID, uid: String, name: String, transportType: UInt32,
                outputChannels: Int, isAlive: Bool, hasJackProperty: Bool,
                isJackConnected: Bool, dataSource: UInt32?) {
        self.id = id
        self.uid = uid
        self.name = name
        self.transportType = transportType
        self.outputChannels = outputChannels
        self.isAlive = isAlive
        self.hasJackProperty = hasJackProperty
        self.isJackConnected = isJackConnected
        self.dataSource = dataSource
    }

    public var connectionKey: String { "\(uid)#\(dataSource ?? 0)" }

    /// Whether this device represents an external physical output suitable for automatic switching on hotplug.
    public var isPhysicalExternalCandidate: Bool {
        guard outputChannels > 0, isAlive else { return false }
        let ignoredTransports: Set<UInt32> = [
            kAudioDeviceTransportTypeVirtual,
            kAudioDeviceTransportTypeAggregate,
            0x66677270, // 'fgrp' kAudioDeviceTransportTypeAutoAggregate
            kAudioDeviceTransportTypeContinuityCaptureWired,
            kAudioDeviceTransportTypeContinuityCaptureWireless,
            kAudioDeviceTransportTypeRemoteScreen,
            kAudioDeviceTransportTypeRemoteStreaming,
            kAudioDeviceTransportTypeAirPlay,
            0x6e756c6c // 'null'
        ]
        if ignoredTransports.contains(transportType) { return false }
        if uid.hasPrefix("CADefaultDeviceAggregate") || name.localizedCaseInsensitiveContains("Aggregate") {
            return false
        }
        if transportType == kAudioDeviceTransportTypeBuiltIn {
            if let source = dataSource {
                if source == 0x6973706b /* 'ispk' */ { return false }
                if source == 0x6864706e /* 'hdpn' */ || source == 0x6573706b /* 'espk' */ || source == 0x6c696e65 /* 'line' */ {
                    return true
                }
            }
            if hasJackProperty && isJackConnected { return true }
            return name.localizedCaseInsensitiveContains("headphone")
                || name.localizedCaseInsensitiveContains("external")
                || name.localizedCaseInsensitiveContains("line out")
        }
        return !hasJackProperty || isJackConnected
    }

    fileprivate var hotplugPriority: Int {
        switch transportType {
        case kAudioDeviceTransportTypeBuiltIn: return 0
        case kAudioDeviceTransportTypeUSB: return 1
        case kAudioDeviceTransportTypeThunderbolt: return 2
        case kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI: return 3
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return 4
        default: return 5
        }
    }
}

/// Automatically switches macOS's default audio output device when external speakers, headphones,
/// or USB/HDMI audio hardware are plugged in, keeping both macOS and running Wine games in sync.
public final class AudioOutputSwitcher: @unchecked Sendable {
    public static let shared = AudioOutputSwitcher()

    public static var disableMarkerURL: URL {
        CellPaths.root.appendingPathComponent("Support/audio-auto-switch-off")
    }

    private struct TrackedListeners {
        var jackBlock: AudioObjectPropertyListenerBlock?
        var sourceBlock: AudioObjectPropertyListenerBlock?
    }

    private let queue = DispatchQueue(label: "dev.cell.audio-output-switcher")
    private var isEnabled = true
    private var started = false
    private var knownKeys: Set<String> = []
    private var devicesListener: AudioObjectPropertyListenerBlock?
    private var devicePropertyListeners: [AudioDeviceID: TrackedListeners] = [:]
    private var pendingWork: DispatchWorkItem?

    private init() {}

    /// Picks the highest-priority newly connected external output device, or nil if nothing eligible was added.
    public static func newlyConnectedDevice(previousKeys: Set<String>, current: [AudioOutputDevice]) -> AudioOutputDevice? {
        let added = current.filter { $0.isPhysicalExternalCandidate && !previousKeys.contains($0.connectionKey) }
        return added.sorted { lhs, rhs in
            if lhs.hotplugPriority != rhs.hotplugPriority {
                return lhs.hotplugPriority < rhs.hotplugPriority
            }
            return lhs.id > rhs.id
        }.first
    }

    /// Writes or removes the Support marker file read dynamically by `libdockname.dylib` inside Wine.
    public static func syncMarkerFile(enabled: Bool) {
        let url = disableMarkerURL
        let fm = FileManager.default
        if enabled {
            if fm.fileExists(atPath: url.path) || FileOps.isSymlink(url) {
                try? fm.removeItem(at: url)
            }
        } else if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = fm.createFile(atPath: url.path, contents: Data())
        }
    }

    public func configure(enabled: Bool) {
        Self.syncMarkerFile(enabled: enabled)
        let env = ProcessInfo.processInfo.environment
        let skipHardwareListeners = env["XCTestConfigurationFilePath"] != nil || env["CELL_UI_SNAPSHOT"] != nil
        queue.async {
            self.isEnabled = enabled
            if !self.started && !skipHardwareListeners {
                self.startListening()
            }
        }
    }

    private func startListening() {
        started = true
        let initial = Self.queryOutputDevices()
        knownKeys = Set(initial.filter(\.isPhysicalExternalCandidate).map(\.connectionKey))
        refreshDeviceListeners(for: initial)

        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleEvaluation()
        }
        let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, queue, block)
        if status == noErr {
            devicesListener = block
        }
    }

    private func refreshDeviceListeners(for devices: [AudioOutputDevice]) {
        let activeIDs = Set(devices.filter { $0.outputChannels > 0 }.map(\.id))
        for (deviceID, tracked) in devicePropertyListeners where !activeIDs.contains(deviceID) {
            if let jackBlock = tracked.jackBlock {
                var jackAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyJackIsConnected,
                    mScope: kAudioObjectPropertyScopeOutput,
                    mElement: kAudioObjectPropertyElementMain
                )
                _ = AudioObjectRemovePropertyListenerBlock(deviceID, &jackAddr, queue, jackBlock)
            }
            if let sourceBlock = tracked.sourceBlock {
                var sourceAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyDataSource,
                    mScope: kAudioObjectPropertyScopeOutput,
                    mElement: kAudioObjectPropertyElementMain
                )
                _ = AudioObjectRemovePropertyListenerBlock(deviceID, &sourceAddr, queue, sourceBlock)
            }
            devicePropertyListeners.removeValue(forKey: deviceID)
        }

        for device in devices where device.outputChannels > 0 && devicePropertyListeners[device.id] == nil {
            var tracked = TrackedListeners()
            var jackAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyJackIsConnected,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(device.id, &jackAddr) {
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.scheduleEvaluation() }
                if AudioObjectAddPropertyListenerBlock(device.id, &jackAddr, queue, block) == noErr {
                    tracked.jackBlock = block
                }
            }
            var sourceAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(device.id, &sourceAddr) {
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.scheduleEvaluation() }
                if AudioObjectAddPropertyListenerBlock(device.id, &sourceAddr, queue, block) == noErr {
                    tracked.sourceBlock = block
                }
            }
            if tracked.jackBlock != nil || tracked.sourceBlock != nil {
                devicePropertyListeners[device.id] = tracked
            }
        }
    }

    private func scheduleEvaluation() {
        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.evaluateChange()
        }
        pendingWork = work
        queue.asyncAfter(deadline: .now() + .milliseconds(120), execute: work)
    }

    private func evaluateChange() {
        let current = Self.queryOutputDevices()
        refreshDeviceListeners(for: current)
        let target = Self.newlyConnectedDevice(previousKeys: knownKeys, current: current)
        knownKeys = Set(current.filter(\.isPhysicalExternalCandidate).map(\.connectionKey))
        if isEnabled, let target {
            _ = Self.setDefaultOutputDevice(target.id)
        }
    }

    @discardableResult
    public static func setDefaultOutputDevice(_ deviceID: AudioDeviceID) -> Bool {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var outputAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var target = deviceID
        let outputStatus = AudioObjectSetPropertyData(systemObject, &outputAddress, 0, nil, size, &target)

        var systemAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var isSettable: DarwinBoolean = false
        if AudioObjectIsPropertySettable(systemObject, &systemAddress, &isSettable) == noErr, isSettable.boolValue {
            var systemTarget = deviceID
            _ = AudioObjectSetPropertyData(systemObject, &systemAddress, 0, nil, size, &systemTarget)
        }
        return outputStatus == noErr
    }

    public static func queryOutputDevices() -> [AudioOutputDevice] {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &devicesAddress, 0, nil, &dataSize) == noErr,
              dataSize > 0 else { return [] }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(systemObject, &devicesAddress, 0, nil, &dataSize, &ids) == noErr else { return [] }

        return ids.compactMap { id in
            let channels = outputChannelCount(of: id)
            guard channels > 0 else { return nil }
            let uid = stringProperty(kAudioDevicePropertyDeviceUID, on: id) ?? "\(id)"
            let name = stringProperty(kAudioObjectPropertyName, on: id) ?? ""
            let transport = uint32Property(kAudioDevicePropertyTransportType, on: id) ?? kAudioDeviceTransportTypeUnknown
            let alive = (uint32Property(kAudioDevicePropertyDeviceIsAlive, on: id) ?? 1) != 0
            var jackAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyJackIsConnected,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            let hasJack = AudioObjectHasProperty(id, &jackAddr)
            let jackConnected = hasJack && (uint32Property(kAudioDevicePropertyJackIsConnected, scope: kAudioObjectPropertyScopeOutput, on: id) ?? 0) != 0
            let source = uint32Property(kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput, on: id)
            return AudioOutputDevice(
                id: id,
                uid: uid,
                name: name,
                transportType: transport,
                outputChannels: channels,
                isAlive: alive,
                hasJackProperty: hasJack,
                isJackConnected: jackConnected,
                dataSource: source
            )
        }
    }

    private static func outputChannelCount(of id: AudioObjectID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, buffer) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(buffer.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func uint32Property(_ selector: AudioObjectPropertySelector,
                                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                                       on id: AudioObjectID) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(id, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, on id: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(id, &address) else { return nil }
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
              let cfString = value?.takeRetainedValue() else { return nil }
        return cfString as String
    }
}
