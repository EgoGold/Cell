import Foundation
import XCTest
@testable import CellCore

final class MemoryAnalyzerTests: XCTestCase {
    func testSystemMemoryAndSelfSampling() throws {
        let sys = SystemMemorySnapshot.capture()
        XCTAssertGreaterThan(sys.totalBytes, 0)
        XCTAssertGreaterThan(sys.usedBytes, 0)

        let usage = try XCTUnwrap(MemorySampler.sampleProcess(pid: getpid()))
        XCTAssertGreaterThan(usage.footprintBytes, 0)
        XCTAssertGreaterThan(usage.residentBytes, 0)

        let sample = MemorySampler.captureSample(containers: [])
        XCTAssertTrue(sample.processes.contains { $0.pid == getpid() && $0.role == .cell })
    }

    func testParseVMMapSummaryAndDiff() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(60)
        let sampleBefore = """
        Process:         ForzaHorizon4.exe [1234]
        Physical footprint:         2.00G
        Physical footprint (peak):  2.10G
        ----

                                        VIRTUAL RESIDENT    DIRTY  SWAPPED VOLATILE   NONVOL    EMPTY   REGION 
        REGION TYPE                        SIZE     SIZE     SIZE     SIZE     SIZE     SIZE     SIZE    COUNT (non-coalesced) 
        ===========                     ======= ========    =====  ======= ========   ======    =====  ======= 
        IOAccelerator                     2.5G   512.0M   480.0M    20.0M       0K       0K       0K     1200 
        Malloc Small                     64.0M    32.0M    32.0M       0K       0K       0K       0K       12         see MALLOC ZONE table below
        VM_ALLOCATE                       1.2G   256.0M   256.0M       0K       0K       0K       0K      400 
        __AUTH                             35K      35K      328       0K       0K       0K       0K       13 
        mapped file                       2.0G   120.0M       0K       0K       0K       0K       0K       90 
        ===========                     ======= ========    =====  ======= ========   ======    =====  ======= 
        TOTAL                             5.8G   920.0M   768.0M    20.0M       0K       0K       0K     1715 

                                         VIRTUAL   RESIDENT      DIRTY    SWAPPED ALLOCATION      BYTES DIRTY+SWAP          REGION
        MALLOC ZONE                         SIZE       SIZE       SIZE       SIZE      COUNT  ALLOCATED  FRAG SIZE  % FRAG   COUNT
        ===========                      =======  =========  =========  =========  =========  =========  =========  ======  ======
        DefaultMallocZone_0x1000           64.0M      32.0M      32.0M         0K        100      20.0M      12.0M     37%      12
        ===========                      =======  =========  =========  =========  =========  =========  =========  ======  ======
        TOTAL                              64.0M      32.0M      32.0M         0K        100      20.0M      12.0M     37%      12
        """
        let sampleAfter = """
        Physical footprint:         4.00G
                                        VIRTUAL RESIDENT    DIRTY  SWAPPED VOLATILE   NONVOL    EMPTY   REGION 
        REGION TYPE                        SIZE     SIZE     SIZE     SIZE     SIZE     SIZE     SIZE    COUNT (non-coalesced) 
        ===========                     ======= ========    =====  ======= ========   ======    =====  ======= 
        IOAccelerator                     5.0G     2.0G     1.8G   220.0M       0K       0K       0K    14200 
        Malloc Small                     96.0M    48.0M    48.0M       0K       0K       0K       0K       18         see MALLOC ZONE table below
        VM_ALLOCATE                       1.2G   260.0M   260.0M       0K       0K       0K       0K      410 
        __AUTH                             35K      35K      328       0K       0K       0K       0K       13 
        mapped file                       2.0G   120.0M       0K       0K       0K       0K       0K       90 
        ===========                     ======= ========    =====  ======= ========   ======    =====  ======= 
        TOTAL                             8.3G     2.4G     2.1G   220.0M       0K       0K       0K    14731 
        """

        let snap0 = try XCTUnwrap(MemoryDeepSnapshot.parseVMMapSummary(
            sampleBefore, pid: 1234, processName: "ForzaHorizon4.exe", timestamp: t0
        ))
        let snap1 = try XCTUnwrap(MemoryDeepSnapshot.parseVMMapSummary(
            sampleAfter, pid: 1234, processName: "ForzaHorizon4.exe", timestamp: t1
        ))

        XCTAssertEqual(snap0.footprintBytes, 2 * 1024 * 1024 * 1024)
        XCTAssertEqual(snap0.totalRegions, 1715)
        XCTAssertEqual(snap0.regions.count, 5)
        XCTAssertEqual(snap0.regions.first { $0.regionType == "IOAccelerator" }?.category, .gpuMetal)
        XCTAssertEqual(VMRegionCategory.classify("owned unmapped (graphics)"), .gpuMetal)
        XCTAssertEqual(snap0.regions.first { $0.regionType == "Malloc Small" }?.category, .nativeHeap)
        XCTAssertEqual(snap0.regions.first { $0.regionType == "VM_ALLOCATE" }?.category, .wineVM)
        XCTAssertEqual(snap0.regions.first { $0.regionType == "mapped file" }?.category, .mappedFiles)
        XCTAssertEqual(snap0.regions.first { $0.regionType == "__AUTH" }?.dirtyBytes, 328)

        let diff = MemoryDeepDiff.diff(from: snap0, to: snap1)
        XCTAssertEqual(diff.elapsedSeconds, 60, accuracy: 0.1)
        XCTAssertEqual(diff.totalRegionCountDelta, 14731 - 1715)
        XCTAssertEqual(diff.regionDeltas.first?.regionType, "IOAccelerator")
        XCTAssertEqual(diff.regionDeltas.first?.regionCountDelta, 13000)
    }

    func testLeakReportDetectsMonotonicLeakAfterWarmup() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let mb: UInt64 = 1024 * 1024
        var samples: [MemorySample] = []

        // 120 seconds total, 10s interval -> 13 samples.
        // Game A warms up 1000 -> 2000 MB in first 20s then stays flat around 2000 MB.
        // Game B climbs ~300 MB every 10s (1800 MB/min) steadily through 120s.
        for i in 0...12 {
            let sec = TimeInterval(i * 10)
            let warmGameFP: UInt64 = i < 2 ? UInt64(1000 + i * 500) * mb : UInt64(2000 + (i % 2 == 0 ? 4 : -4)) * mb
            let leakyGameFP: UInt64 = UInt64(1000 + i * 300) * mb
            let sys = SystemMemorySnapshot(
                totalBytes: 16 * 1024 * mb,
                activeBytes: 4000 * mb,
                inactiveBytes: 1000 * mb,
                wiredBytes: UInt64(2000 + i * 250) * mb,
                compressedBytes: UInt64(500 + i * 150) * mb,
                freeBytes: 1000 * mb,
                swapTotalBytes: 4096 * mb,
                swapUsedBytes: UInt64(i * 50) * mb,
                pressureLevel: i >= 10 ? .warning : .normal
            )
            let procs = [
                ProcessMemorySnapshot(
                    pid: 100, name: "HealthyGame.exe", executable: "C:\\HealthyGame.exe", role: .game,
                    startedAt: t0, footprintBytes: warmGameFP, peakFootprintBytes: warmGameFP,
                    residentBytes: warmGameFP, wiredBytes: 0, diskReadBytes: 0, diskWriteBytes: 0, cpuTimeSeconds: Double(i)
                ),
                ProcessMemorySnapshot(
                    pid: 200, name: "LeakyGame.exe", executable: "C:\\LeakyGame.exe", role: .game,
                    startedAt: t0, footprintBytes: leakyGameFP, peakFootprintBytes: leakyGameFP,
                    residentBytes: leakyGameFP, wiredBytes: 0, diskReadBytes: 0, diskWriteBytes: UInt64(i * 10) * mb,
                    cpuTimeSeconds: Double(i * 2)
                )
            ]
            samples.append(MemorySample(timestamp: t0.addingTimeInterval(sec), system: sys, processes: procs))
        }

        let report = MemoryLeakReport.analyze(samples: samples)
        XCTAssertEqual(report.overallSeverity, .criticalLeak)
        XCTAssertEqual(report.maxPressureLevel, .warning)
        let leaky = report.processSummaries.first { $0.pid == 200 }
        let healthy = report.processSummaries.first { $0.pid == 100 }
        XCTAssertEqual(leaky?.severity, .criticalLeak)
        XCTAssertGreaterThan(leaky?.slopeBytesPerMinute ?? 0, 1000 * Double(mb))
        XCTAssertEqual(healthy?.severity, .healthy)
        XCTAssertTrue(report.markdownSummary(recordingTitle: "Test").contains("LeakyGame.exe"))
    }

    func testJetsamRecordParsing() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("jetsam-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let ipsURL = dir.appendingPathComponent("JetsamEvent-2026-11-25-120246.ips")
        let ips = """
        {"app_name":"ReportCrash","timestamp":"2026-11-25 12:02:46.00 +0800"}
        {"date":"2026-11-25 12:02:46.00 +0800","largestProcess":"ForzaHorizon4.exe","pageSize":16384,"memoryStatus":{"compressorSize":1000,"memoryPages":{"wired":2000}},"processes":[{"pid":86954,"name":"ForzaHorizon4.exe","rpages":65536,"mem_regions":48372,"physicalPages":{"internal":[10000,10000]},"reason":null}]}
        """
        try Data(ips.utf8).write(to: ipsURL)

        let events = JetsamRecord.recentJetsamEvents(in: dir, limit: 5)
        XCTAssertEqual(events.count, 1)
        let first = try XCTUnwrap(events.first)
        XCTAssertEqual(first.largestProcess, "ForzaHorizon4.exe")
        XCTAssertEqual(first.wiredBytes, 2000 * 16_384)
        let proc = try XCTUnwrap(first.notableProcesses.first)
        XCTAssertEqual(proc.footprintBytes, 65536 * 16_384)
        XCTAssertEqual(proc.internalBytes, 20000 * 16_384)
        XCTAssertEqual(proc.nonInternalBytes, (65536 - 20000) * 16_384)
        XCTAssertEqual(proc.regionCount, 48372)
    }

    func testMemoryRecordingStoreAndSessionRecorder() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("rec-store-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let store = MemoryRecordingStore(directory: dir)
        let recorder = MemorySessionRecorder()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        recorder.start(title: "Unit Test", at: start)
        XCTAssertTrue(recorder.isRecording)

        let sys = SystemMemorySnapshot(
            totalBytes: 16_000_000_000, activeBytes: 4_000_000_000, inactiveBytes: 2_000_000_000,
            wiredBytes: 2_000_000_000, compressedBytes: 500_000_000, freeBytes: 2_000_000_000,
            swapTotalBytes: 2_000_000_000, swapUsedBytes: 100_000_000, pressureLevel: .normal
        )
        recorder.append(MemorySample(timestamp: start, system: sys, processes: []))
        recorder.append(MemorySample(timestamp: start.addingTimeInterval(5), system: sys, processes: []))

        let finished = try XCTUnwrap(recorder.stop(at: start.addingTimeInterval(5)))
        XCTAssertFalse(recorder.isRecording)

        let savedURL = try store.save(finished)
        XCTAssertTrue(fm.fileExists(atPath: savedURL.path))
        let listed = store.list()
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed.first?.title, "Unit Test")
        XCTAssertNotNil(store.load(id: finished.id))

        let mdURL = try store.exportMarkdown(id: finished.id)
        XCTAssertTrue(fm.fileExists(atPath: mdURL.path))
        try store.delete(id: finished.id)
        XCTAssertTrue(store.list().isEmpty)
    }
}
