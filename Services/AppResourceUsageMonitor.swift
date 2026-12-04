import Combine
import Darwin
import Foundation
import IOKit

/// 资源监控统计维度：本应用进程族 vs 整机全局占用。
enum ResourceUsageScope: String, CaseIterable, Hashable, Sendable {
    case app
    case system
}

/// 实时资源占用快照（同时承载本应用进程族与整机全局两种口径）。
struct AppResourceUsageSnapshot: Equatable, Sendable {
    /// 当前快照对应的统计维度。
    var scope: ResourceUsageScope
    /// CPU 占用率（0...100%，本应用与全局均按整机全部逻辑核心归一化）。首次采样差值未就绪前为 nil。
    var cpuPercent: Double?
    /// GPU 占用率（0...100%）。本应用源自 IOAccelerator `accumulatedGPUTime` 增量，全局源自 `PerformanceStatistics`。
    var gpuPercent: Double?
    /// 内存占用（字节）。本应用为进程族 `ri_phys_footprint` 之和，全局为系统已用内存（活动监视器口径）。
    var memoryBytes: UInt64
    /// 活跃进程数（本应用维度有效；全局维度为 0）。
    var processCount: Int
    /// 主机物理内存总量（字节）。
    var systemMemoryBytes: UInt64
    /// 主机活跃逻辑核心数。
    var logicalCoreCount: Int

    static func empty(scope: ResourceUsageScope) -> AppResourceUsageSnapshot {
        AppResourceUsageSnapshot(
            scope: scope,
            cpuPercent: nil,
            gpuPercent: nil,
            memoryBytes: 0,
            processCount: 0,
            systemMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            logicalCoreCount: max(1, ProcessInfo.processInfo.activeProcessorCount)
        )
    }

    static let empty = AppResourceUsageSnapshot.empty(scope: .app)

    var formattedCPU: String {
        guard let cpuPercent else { return "--" }
        return String(format: "%.1f%%", cpuPercent)
    }

    var formattedGPU: String {
        guard let gpuPercent else { return "--" }
        return String(format: "%.1f%%", gpuPercent)
    }

    /// 全局内存占用百分比（0...100%）。
    var memoryPercent: Double? {
        guard memoryBytes > 0, systemMemoryBytes > 0 else { return nil }
        return min(100.0, max(0, (Double(memoryBytes) / Double(systemMemoryBytes)) * 100.0))
    }

    var formattedMemory: String {
        guard memoryBytes > 0 else { return "--" }
        let gib: Double = 1_073_741_824
        let mib: Double = 1_048_576

        if scope == .system {
            let pct = memoryPercent ?? 0
            let gb = Double(memoryBytes) / gib
            return String(format: "%.0f%% · %.1f GB", pct, gb)
        }

        if Double(memoryBytes) >= gib {
            return String(format: "%.2f GB", Double(memoryBytes) / gib)
        }
        let mb = Double(memoryBytes) / mib
        if mb >= 100 {
            return String(format: "%.0f MB", mb)
        }
        return String(format: "%.1f MB", mb)
    }

    /// 进度条比例（0...1）：整机 CPU 0...100%。
    var cpuProgress: Double {
        guard let cpuPercent else { return 0 }
        return min(max(cpuPercent / 100.0, 0), 1)
    }

    /// 进度条比例（0...1）：GPU 0...100%。
    var gpuProgress: Double {
        guard let gpuPercent else { return 0 }
        return min(max(gpuPercent / 100.0, 0), 1)
    }

    /// 进度条比例（0...1）：本应用按 2 GB 参考刻度；全局按整机物理内存总量。
    var memoryProgress: Double {
        guard memoryBytes > 0 else { return 0 }
        let referenceBytes: Double = switch scope {
        case .app:
            Double(min(systemMemoryBytes, 2 * 1_073_741_824))
        case .system:
            Double(systemMemoryBytes)
        }
        guard referenceBytes > 0 else { return 0 }
        return min(max(Double(memoryBytes) / referenceBytes, 0), 1)
    }
}

/// 按需轮询 WaifuX 进程族与整机全局的 CPU / GPU / 内存占用。
/// 仅在资源卡片展开时运行，收起或弹窗关闭时立即取消，零后台开销；
/// 同一次采样同时产出本应用与全局快照，切换维度零延迟；
/// 不读取 UserDefaults，遵循 macOS 26+ 单例初始化约束。
@MainActor
final class AppResourceUsageMonitor: ObservableObject {
    @Published private(set) var appSnapshot = AppResourceUsageSnapshot.empty(scope: .app)
    @Published private(set) var systemSnapshot = AppResourceUsageSnapshot.empty(scope: .system)

    var snapshot: AppResourceUsageSnapshot { appSnapshot }

    func snapshot(for scope: ResourceUsageScope) -> AppResourceUsageSnapshot {
        switch scope {
        case .app: appSnapshot
        case .system: systemSnapshot
        }
    }

    private var samplingTask: Task<Void, Never>?
    private let initialDeltaDelay: Duration = .milliseconds(350)
    private let steadyInterval: Duration = .seconds(1)

    init() {}

    deinit {
        samplingTask?.cancel()
    }

    func start() {
        guard samplingTask == nil else { return }
        let initialDelay = initialDeltaDelay
        let interval = steadyInterval

        samplingTask = Task(priority: .utility) { [weak self] in
            var previous: AppResourceUsageSampler.RawSample?
            var isFirstDelta = true

            while !Task.isCancelled {
                let sample = await Task.detached(priority: .utility) {
                    AppResourceUsageSampler.captureRawSample()
                }.value
                guard !Task.isCancelled else { return }

                let computed = AppResourceUsageSampler.buildSnapshots(
                    previous: previous,
                    current: sample
                )
                previous = sample

                await MainActor.run { [weak self] in
                    self?.appSnapshot = computed.app
                    self?.systemSnapshot = computed.system
                }

                let sleepDuration = isFirstDelta ? initialDelay : interval
                isFirstDelta = false
                try? await Task.sleep(for: sleepDuration)
            }
        }
    }

    func stop() {
        samplingTask?.cancel()
        samplingTask = nil
    }
}

// MARK: - 无状态底层采样器

enum AppResourceUsageSampler {
    struct ProcessBirthKey: Hashable, Sendable {
        let pid: Int32
        let startedSeconds: UInt64
        let startedMicroseconds: UInt64
    }

    struct ProcessMetrics: Sendable {
        let cpuNanoseconds: Double
        let memoryBytes: UInt64
        let gpuNanoseconds: UInt64
    }

    struct HostCPUTicks: Sendable {
        let user: UInt64
        let system: UInt64
        let idle: UInt64
        let nice: UInt64
    }

    struct RawSample: Sendable {
        let wallNanoseconds: UInt64
        let processes: [ProcessBirthKey: ProcessMetrics]
        let systemMemoryBytes: UInt64
        let logicalCoreCount: Int
        let hostCPUTicks: HostCPUTicks?
        let systemGPUUtilization: Double?
        let systemMemoryUsedBytes: UInt64
    }

    private static let nanosecondsPerMachTick: Double = {
        var info = mach_timebase_info_data_t()
        let kr = mach_timebase_info(&info)
        guard kr == KERN_SUCCESS, info.denom > 0 else { return 1.0 }
        return Double(info.numer) / Double(info.denom)
    }()

    private static let primaryRootNames: Set<String> = [
        "WaifuX",
        "WaifuXHelper",
        "WaifuXWallpaperExtension",
    ]

    private static let auxiliaryRendererNames: Set<String> = [
        "wallpaper-wgpu",
        "wallpaperengine-cli",
        "wallpaper-video-renderer",
    ]

    static func captureRawSample() -> RawSample {
        let wallNs = DispatchTime.now().uptimeNanoseconds
        let family = discoverWaifuXFamily()
        let familyPIDs = Set(family.map(\.pid))
        let accelerator = collectAcceleratorMetrics(for: familyPIDs)
        let hostCPUTicks = readHostCPUTicks()
        let totalMemory = ProcessInfo.processInfo.physicalMemory
        let systemMemoryUsed = min(readSystemMemoryUsedBytes(), totalMemory)

        var metrics: [ProcessBirthKey: ProcessMetrics] = [:]
        metrics.reserveCapacity(family.count)

        for key in family {
            let (cpuNs, memBytes) = readProcessRUsage(pid: key.pid)
            let gpuNs = accelerator.gpuTimeByPID[key.pid] ?? 0
            metrics[key] = ProcessMetrics(
                cpuNanoseconds: cpuNs,
                memoryBytes: memBytes,
                gpuNanoseconds: gpuNs
            )
        }

        return RawSample(
            wallNanoseconds: wallNs,
            processes: metrics,
            systemMemoryBytes: totalMemory,
            logicalCoreCount: max(1, ProcessInfo.processInfo.activeProcessorCount),
            hostCPUTicks: hostCPUTicks,
            systemGPUUtilization: accelerator.systemGPUUtilization,
            systemMemoryUsedBytes: systemMemoryUsed
        )
    }

    static func buildSnapshot(previous: RawSample?, current: RawSample) -> AppResourceUsageSnapshot {
        buildSnapshots(previous: previous, current: current).app
    }

    static func buildSnapshots(
        previous: RawSample?,
        current: RawSample
    ) -> (app: AppResourceUsageSnapshot, system: AppResourceUsageSnapshot) {
        var totalMemory: UInt64 = 0
        for item in current.processes.values {
            totalMemory &+= item.memoryBytes
        }

        var appCPUPercent: Double?
        var appGPUPercent: Double?

        if let previous, current.wallNanoseconds > previous.wallNanoseconds {
            let deltaWallNs = Double(current.wallNanoseconds - previous.wallNanoseconds)
            if deltaWallNs >= 1_000_000 { // >= 1ms
                var deltaCPUNs: Double = 0
                var deltaGPUNs: Double = 0

                for (key, cur) in current.processes {
                    guard let prev = previous.processes[key] else { continue }
                    if cur.cpuNanoseconds >= prev.cpuNanoseconds {
                        deltaCPUNs += (cur.cpuNanoseconds - prev.cpuNanoseconds)
                    }
                    if cur.gpuNanoseconds >= prev.gpuNanoseconds {
                        deltaGPUNs += Double(cur.gpuNanoseconds - prev.gpuNanoseconds)
                    }
                }

                let coreCount = Double(max(1, current.logicalCoreCount))
                appCPUPercent = min(100.0, max(0, (deltaCPUNs / (deltaWallNs * coreCount)) * 100.0))
                appGPUPercent = min(100.0, max(0, (deltaGPUNs / deltaWallNs) * 100.0))
            }
        }

        var systemCPUPercent: Double?
        if let prevTicks = previous?.hostCPUTicks, let curTicks = current.hostCPUTicks {
            let dUser = curTicks.user >= prevTicks.user ? curTicks.user - prevTicks.user : 0
            let dSystem = curTicks.system >= prevTicks.system ? curTicks.system - prevTicks.system : 0
            let dIdle = curTicks.idle >= prevTicks.idle ? curTicks.idle - prevTicks.idle : 0
            let dNice = curTicks.nice >= prevTicks.nice ? curTicks.nice - prevTicks.nice : 0
            let total = dUser &+ dSystem &+ dIdle &+ dNice
            if total > 0 {
                let active = dUser &+ dSystem &+ dNice
                systemCPUPercent = min(100.0, max(0, (Double(active) / Double(total)) * 100.0))
            }
        }

        let appSnapshot = AppResourceUsageSnapshot(
            scope: .app,
            cpuPercent: appCPUPercent,
            gpuPercent: appGPUPercent,
            memoryBytes: totalMemory,
            processCount: current.processes.count,
            systemMemoryBytes: current.systemMemoryBytes,
            logicalCoreCount: current.logicalCoreCount
        )

        let systemSnapshot = AppResourceUsageSnapshot(
            scope: .system,
            cpuPercent: systemCPUPercent,
            gpuPercent: current.systemGPUUtilization.map { min(100.0, max(0, $0)) },
            memoryBytes: current.systemMemoryUsedBytes,
            processCount: 0,
            systemMemoryBytes: current.systemMemoryBytes,
            logicalCoreCount: current.logicalCoreCount
        )

        return (appSnapshot, systemSnapshot)
    }

    // MARK: - 进程族发现

    private static func discoverWaifuXFamily() -> [ProcessBirthKey] {
        let uid = getuid()
        let selfPID = getpid()

        let estimated = Int(proc_listallpids(nil, 0))
        let capacity = max(1024, estimated + 128)
        var pids = [Int32](repeating: 0, count: capacity)
        let byteCount = Int32(capacity * MemoryLayout<Int32>.stride)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, byteCount) }
        guard count > 0 else {
            if let info = readBSDInfo(pid: selfPID) {
                return [ProcessBirthKey(
                    pid: selfPID,
                    startedSeconds: info.pbi_start_tvsec,
                    startedMicroseconds: info.pbi_start_tvusec
                )]
            }
            return []
        }

        var childrenByParent: [Int32: [Int32]] = [:]
        var keyByPID: [Int32: ProcessBirthKey] = [:]
        var rootPIDs: [Int32] = []

        for pid in pids.prefix(min(Int(count), capacity)) where pid > 1 {
            guard let info = readBSDInfo(pid: pid),
                  info.pbi_uid == uid,
                  info.pbi_status != UInt32(SZOMB) else { continue }

            let key = ProcessBirthKey(
                pid: pid,
                startedSeconds: info.pbi_start_tvsec,
                startedMicroseconds: info.pbi_start_tvusec
            )
            keyByPID[pid] = key
            childrenByParent[Int32(info.pbi_ppid), default: []].append(pid)

            if pid == selfPID {
                rootPIDs.append(pid)
                continue
            }

            let name = processName(from: info)
            if primaryRootNames.contains(name) {
                rootPIDs.append(pid)
            } else if auxiliaryRendererNames.contains(name), isWaifuXOwnedPath(pid: pid) {
                rootPIDs.append(pid)
            }
        }

        var visited = Set<Int32>()
        var queue = rootPIDs
        var result: [ProcessBirthKey] = []
        var head = 0

        while head < queue.count {
            let pid = queue[head]
            head += 1
            guard visited.insert(pid).inserted, let key = keyByPID[pid] else { continue }
            result.append(key)
            if let children = childrenByParent[pid] {
                queue.append(contentsOf: children)
            }
        }

        return result
    }

    private static func readBSDInfo(pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    private static func processName(from info: proc_bsdinfo) -> String {
        var name = info.pbi_name
        let primary = withUnsafeBytes(of: &name) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        if !primary.isEmpty { return primary }
        var comm = info.pbi_comm
        return withUnsafeBytes(of: &comm) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    private static func isWaifuXOwnedPath(pid: Int32) -> Bool {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            .lowercased()
        return path.contains("waifux") || path.contains("wallhaven")
    }

    // MARK: - CPU 与物理内存（proc_pid_rusage）

    private static func readProcessRUsage(pid: Int32) -> (cpuNanoseconds: Double, memoryBytes: UInt64) {
        var info = rusage_info_current()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0)
            }
        }
        guard status == 0 else { return (0, 0) }
        let cpuTicks = info.ri_user_time &+ info.ri_system_time
        let cpuNs = Double(cpuTicks) * nanosecondsPerMachTick
        let memory = info.ri_phys_footprint > 0 ? info.ri_phys_footprint : info.ri_resident_size
        return (cpuNs, memory)
    }

    // MARK: - 整机 CPU 与内存（Mach host_statistics）

    private static func readHostCPUTicks() -> HostCPUTicks? {
        var load = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let kr = withUnsafeMutablePointer(to: &load) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return HostCPUTicks(
            user: UInt64(load.cpu_ticks.0),
            system: UInt64(load.cpu_ticks.1),
            idle: UInt64(load.cpu_ticks.2),
            nice: UInt64(load.cpu_ticks.3)
        )
    }

    private static func readSystemMemoryUsedBytes() -> UInt64 {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size
        )
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }

        var pageSize: vm_size_t = 0
        if host_page_size(mach_host_self(), &pageSize) != KERN_SUCCESS || pageSize == 0 {
            pageSize = vm_size_t(getpagesize())
        }
        // 与活动监视器「已使用内存」口径一致：App 内存 (internal - purgeable) + 联动内存 (wired) + 被压缩 (compressor)。
        let appPages = stats.internal_page_count >= stats.purgeable_count
            ? UInt64(stats.internal_page_count - stats.purgeable_count)
            : 0
        let wiredPages = UInt64(stats.wire_count)
        let compressedPages = UInt64(stats.compressor_page_count)
        return (appPages &+ wiredPages &+ compressedPages) &* UInt64(pageSize)
    }

    // MARK: - GPU 指标（IOKit IOAccelerator 单次遍历同时采整机与进程级）

    private struct AcceleratorMetrics {
        let gpuTimeByPID: [Int32: UInt64]
        let systemGPUUtilization: Double?
    }

    private static func collectAcceleratorMetrics(for targetPIDs: Set<Int32>) -> AcceleratorMetrics {
        guard let matching = IOServiceMatching("IOAccelerator") else {
            return AcceleratorMetrics(gpuTimeByPID: [:], systemGPUUtilization: nil)
        }

        var acceleratorIterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &acceleratorIterator) == KERN_SUCCESS else {
            return AcceleratorMetrics(gpuTimeByPID: [:], systemGPUUtilization: nil)
        }
        defer { IOObjectRelease(acceleratorIterator) }

        var gpuTimeByPID: [Int32: UInt64] = [:]
        var maxSystemGPU: Double?

        while true {
            let accelerator = IOIteratorNext(acceleratorIterator)
            guard accelerator != 0 else { break }
            defer { IOObjectRelease(accelerator) }

            if let perfStats = IORegistryEntryCreateCFProperty(
                accelerator,
                "PerformanceStatistics" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? [String: Any],
               let util = extractSystemGPUUtilization(from: perfStats) {
                if let currentMax = maxSystemGPU {
                    maxSystemGPU = max(currentMax, util)
                } else {
                    maxSystemGPU = util
                }
            }

            guard !targetPIDs.isEmpty else { continue }

            var childIterator: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &childIterator) == KERN_SUCCESS else {
                continue
            }
            defer { IOObjectRelease(childIterator) }

            while true {
                let child = IOIteratorNext(childIterator)
                guard child != 0 else { break }
                defer { IOObjectRelease(child) }

                guard let creatorObj = IORegistryEntryCreateCFProperty(
                    child,
                    "IOUserClientCreator" as CFString,
                    kCFAllocatorDefault,
                    0
                )?.takeRetainedValue() as? String,
                      let pid = parseCreatorPID(creatorObj),
                      targetPIDs.contains(pid) else {
                    continue
                }

                guard let appUsage = IORegistryEntryCreateCFProperty(
                    child,
                    "AppUsage" as CFString,
                    kCFAllocatorDefault,
                    0
                )?.takeRetainedValue() as? [[String: Any]] else {
                    continue
                }

                var sum: UInt64 = 0
                for entry in appUsage {
                    if let num = entry["accumulatedGPUTime"] as? NSNumber {
                        sum &+= num.uint64Value
                    }
                }
                gpuTimeByPID[pid, default: 0] &+= sum
            }
        }

        return AcceleratorMetrics(
            gpuTimeByPID: gpuTimeByPID,
            systemGPUUtilization: maxSystemGPU
        )
    }

    private static func extractSystemGPUUtilization(from perfStats: [String: Any]) -> Double? {
        for key in ["Device Utilization %", "GPU Activity(%)", "Renderer Utilization %"] {
            if let num = perfStats[key] as? NSNumber {
                return num.doubleValue
            }
        }
        return nil
    }

    private static func parseCreatorPID(_ creator: String) -> Int32? {
        guard creator.hasPrefix("pid ") else { return nil }
        let rest = creator.dropFirst(4)
        let digits = rest.prefix { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return Int32(digits)
    }
}
