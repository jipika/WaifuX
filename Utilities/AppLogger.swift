import Darwin
import Foundation
import os.log

// MARK: - WaifuX 结构化日志系统
/// 统一日志输出：控制台（OSLog）+ 文件（ApplicationSupport/waifux.log）
/// 用途：排查用户端异常（卡死、加载中、滚动冻结等）
///
/// 使用方式：
///   AppLogger.info("API", "请求开始", ["url": url])
///   AppLogger.error("Download", "下载失败", ["error": error.localizedDescription])
// MARK: - 日志级别
enum AppLogLevel: String, CaseIterable {
    case debug = "DEBUG"
    case info  = "INFO"
    case warn  = "WARN"
    case error = "ERROR"

    var emoji: String {
        switch self {
        case .debug: return "🔍"
        case .info:  return "ℹ️"
        case .warn:  return "⚠️"
        case .error: return "❌"
        }
    }

    // os log type 映射
    func osLogType() -> OSLogType {
        switch self {
        case .debug: return .default
        case .info:  return .info
        case .warn:  return .default
        case .error: return .error
        }
    }
}

// MARK: - 模块分类（方便过滤）
enum AppLogModule: String, CaseIterable {
    case general     = "General"
    case api         = "API"
    case download    = "Download"
    case ui          = "UI"
    case grid        = "Grid"        // RecyclableGridView 相关
    case wallpaper   = "Wallpaper"
    case screenSaver = "ScreenSaver" // 仅低频的同步与组件刷新结果
    case media       = "Media"
    case anime       = "Anime"
    case video       = "Video"
    case network     = "Network"
    case directConnect = "DirectConnect" // 低频、限流的无代理直连诊断
    case storage     = "Storage"
    case startup     = "Startup"
    case performance = "Performance" // 仅限下方合并限频诊断；Release 也保留
}

// MARK: - 低噪声交互性能诊断（App / Helper 共用）
enum InteractionPerformancePoint: String, CaseIterable, Sendable {
    case menuOpen, menuRefresh, libraryWallpaperBuild, libraryMediaBuild
    case thumbnailIO, thumbnailGeneration, helperSnapshot, helperCommandQueue, mainThreadStall

    var thresholdMS: Double {
        switch self {
        case .menuOpen: return 100
        case .thumbnailIO, .thumbnailGeneration: return 500
        case .helperCommandQueue: return 150
        case .mainThreadStall: return 2500
        default: return 50
        }
    }
}

/// 纯数据窗口，单调时钟；所有类别共享每进程一分钟一条的自动输出预算。
/// observations 是慢操作/迟到观测次数，不把同一长卡顿误称为多个独立故障。
struct InteractionPerformanceWindow: Sendable {
    struct Observation: Sendable {
        var count = 0
        var peakMS: Double = 0
        var metadata: [String: String] = [:]
    }
    struct Summary: Sendable {
        let observations: [InteractionPerformancePoint: Observation]
    }
    private(set) var pending: [InteractionPerformancePoint: Observation] = [:]
    private var nextEmission: TimeInterval?
    static let interval: TimeInterval = 60

    mutating func record(_ point: InteractionPerformancePoint, milliseconds: Double,
                         metadata: [String: String], now: TimeInterval) -> Summary? {
        guard milliseconds.isFinite, milliseconds >= point.thresholdMS else { return nil }
        var observation = pending[point] ?? Observation()
        observation.count = min(observation.count + 1, 1_000_000)
        if milliseconds >= observation.peakMS {
            observation.peakMS = milliseconds
            // 固定类别、最多十二个短字段。不保留项目/路径数组，不拼动态节流 key。
            observation.metadata = metadata.keys.sorted().prefix(12).reduce(into: [:]) { result, key in
                result[String(key.prefix(40))] = String((metadata[key] ?? "").replacingOccurrences(of: "\n", with: " ").prefix(120))
            }
        }
        pending[point] = observation
        return flush(now: now)
    }

    mutating func flush(now: TimeInterval, force: Bool = false) -> Summary? {
        guard !pending.isEmpty, force || now >= (nextEmission ?? now) else { return nil }
        let summary = Summary(observations: pending)
        pending.removeAll(keepingCapacity: true)
        nextEmission = now + Self.interval
        return summary
    }

    func flushDelay(now: TimeInterval) -> TimeInterval? {
        pending.isEmpty ? nil : max(0, (nextEmission ?? now) - now)
    }
}

/// 正常操作只读一次单调时钟；超阈值才聚合。无常驻轮询、无额外 sample 子进程。
/// 被抑制的慢操作由一个按需单次回调补摘要，安静后不再唤醒/输出。
final class InteractionPerformanceLog: @unchecked Sendable {
    private static let shared = InteractionPerformanceLog()
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.waifux.performance-log", qos: .utility)
    private var window = InteractionPerformanceWindow()
    private var flushScheduled = false

    static func record(_ point: InteractionPerformancePoint, since start: TimeInterval,
                       metadata: @autoclosure () -> [String: String] = [:]) {
        record(point, milliseconds: (ProcessInfo.processInfo.systemUptime - start) * 1000, metadata: metadata())
    }

    static func record(_ point: InteractionPerformancePoint, milliseconds: Double,
                       metadata: @autoclosure () -> [String: String] = [:]) {
        guard milliseconds.isFinite, milliseconds >= point.thresholdMS else { return }
        shared.recordSlow(point, milliseconds: milliseconds, metadata: metadata())
    }

    private func recordSlow(_ point: InteractionPerformancePoint, milliseconds: Double,
                            metadata: [String: String]) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let summary = window.record(point, milliseconds: milliseconds, metadata: metadata, now: now)
        scheduleFlushIfNeeded(now: now)
        if let summary { queue.async { self.write(summary) } }
        lock.unlock()
    }

    /// 调用方持 lock。无论多少慢事件，最多一个待执行的单次回调。
    private func scheduleFlushIfNeeded(now: TimeInterval) {
        guard !flushScheduled, let delay = window.flushDelay(now: now) else { return }
        flushScheduled = true
        queue.asyncAfter(deadline: .now() + delay) { self.flush() }
    }

    private func flush() {
        lock.lock()
        flushScheduled = false
        let now = ProcessInfo.processInfo.systemUptime
        let summary = window.flush(now: now)
        scheduleFlushIfNeeded(now: now)
        lock.unlock()
        if let summary { write(summary) }
    }

    /// 仅手动导出例外：补齐本进程尚未写出的摘要，然后由导出入口等文件队列落盘。
    static func flushForExport() {
        shared.queue.sync {
            shared.lock.lock()
            let summary = shared.window.flush(now: ProcessInfo.processInfo.systemUptime, force: true)
            shared.lock.unlock()
            if let summary { shared.write(summary) }
        }
    }

    private func write(_ summary: InteractionPerformanceWindow.Summary) {
        let points = summary.observations.keys.sorted { $0.rawValue < $1.rawValue }.map { point in
            let value = summary.observations[point]!
            let context = value.metadata.keys.sorted().map { "\($0)=\(value.metadata[$0]!)" }.joined(separator: ",")
            let peak = String(format: "%.0f", value.peakMS)
            return "\(point.rawValue){observations=\(value.count),peakMS=\(peak),\(context)}"
        }.joined(separator: "; ")
        #if WAIFUX_HELPER
        let role = "Helper"
        #else
        let role = "App"
        #endif
        AppLogger.info(.performance, "PERF_SLOW", metadata: [
            "process": role,
            "pid": ProcessInfo.processInfo.processIdentifier,
            "autoIntervalSeconds": Int(InteractionPerformanceWindow.interval),
            "points": points
        ])
    }
}

// MARK: - Logger 入口
final class AppLogger: @unchecked Sendable {

    /// 单例
    static let shared = AppLogger()

    // MARK: - 配置
    /// 最大保留文件大小（字节），超过后截断旧内容，默认 2MB
    private let maxLogFileSize: UInt64 = 2 * 1024 * 1024

    /// 文件路径
    private lazy var logFileURL: URL? = {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let waifuXDir = appSupport.appendingPathComponent("WaifuX", isDirectory: true)
        try? FileManager.default.createDirectory(at: waifuXDir, withIntermediateDirectories: true)
        return waifuXDir.appendingPathComponent("waifux.log")
    }()

    // os.log subsystem
    private static let subsystem = "com.waifux.app"
    private static let oslog = OSLog(subsystem: subsystem, category: "WaifuX")

    // 队列保证线程安全写入文件
    private let queue = DispatchQueue(label: "com.waifux.logger", qos: .utility)

    private init() {}

    // MARK: - 公开接口

    static func debug(_ module: AppLogModule = .general,
                      _ message: @autoclosure () -> String,
                      metadata: [String: Any]? = nil) {
        shared.log(.debug, module, message(), metadata)
    }

    static func info(_ module: AppLogModule = .general,
                     _ message: @autoclosure () -> String,
                     metadata: [String: Any]? = nil) {
        shared.log(.info, module, message(), metadata)
    }

    static func warn(_ module: AppLogModule = .general,
                     _ message: @autoclosure () -> String,
                     metadata: [String: Any]? = nil) {
        shared.log(.warn, module, message(), metadata)
    }

    static func error(_ module: AppLogModule = .general,
                      _ message: @autoclosure () -> String,
                      metadata: [String: Any]? = nil) {
        shared.log(.error, module, message(), metadata)
    }

    /// 节流日志：同一 `key` 在 `interval` 秒内只写一次。
    ///
    /// 用于「状态型 / 高频」打点（动画进出、窗口遮挡、前台激活、卡顿采样等）：
    /// 保留首条与语义，避免同一状态每秒刷一行。`key` 必须是固定枚举式字符串，
    /// 不要把路径/ID 等动态值拼进去，否则节流表会被撑爆。
    static func throttled(_ level: AppLogLevel = .debug,
                          _ module: AppLogModule = .general,
                          key: String,
                          interval: TimeInterval = 30,
                          _ message: @autoclosure () -> String,
                          metadata: [String: Any]? = nil) {
        guard shared.shouldWriteThrottled(key: key, interval: interval) else { return }
        shared.log(level, module, message(), metadata)
    }

    /// 判断某个固定 key 是否已过节流窗口；用于「先节流再执行昂贵操作」的场景
    /// （例如主线程卡顿采样会 spawn `/usr/bin/sample`，不能每次卡顿都跑）。
    static func shouldThrottle(key: String, interval: TimeInterval) -> Bool {
        shared.shouldWriteThrottled(key: key, interval: interval)
    }

    // MARK: - 节流表

    private let throttleLock = NSLock()
    private var throttleLastWrite: [String: Date] = [:]

    private func shouldWriteThrottled(key: String, interval: TimeInterval) -> Bool {
        let now = Date()
        throttleLock.lock()
        defer { throttleLock.unlock() }
        if let last = throttleLastWrite[key], now.timeIntervalSince(last) < interval {
            return false
        }
        if throttleLastWrite.count >= 256 {
            // 先清过期项（5 分钟未再触发），仍超出则只保留最近 64 个 key。
            let cutoff = now.addingTimeInterval(-300)
            throttleLastWrite = throttleLastWrite.filter { $0.value > cutoff }
            if throttleLastWrite.count >= 256 {
                let newest = throttleLastWrite.sorted { $0.value < $1.value }.suffix(64)
                throttleLastWrite = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
            }
        }
        throttleLastWrite[key] = now
        return true
    }

    /// 记录耗时操作（自动计算 duration）
    static func timing<T>(_ module: AppLogModule = .general,
                          _ label: String,
                          operation: () async throws -> T) async rethrows -> T {
        let start = Date()
        AppLogger.info(module, "\(label) 开始")
        defer {
            let elapsed = Date().timeIntervalSince(start)
            AppLogger.info(module, "\(label) 结束 耗时:\(String(format: "%.2f", elapsed))s")
        }
        return try await operation()
    }

    // MARK: - 核心写入

    private func log(_ level: AppLogLevel,
                     _ module: AppLogModule,
                     _ message: String,
                     _ metadata: [String: Any]?) {

        let timestamp = ISO8601DateFormatter().string(from: Date())
        let metaStr = formatMetadata(metadata)
        let line = "\(timestamp) [\(level.rawValue)] [\(module.rawValue)] \(message)\(metaStr)"

#if DEBUG
        // 1. 控制台输出（带 emoji + 颜色）
        print("\(level.emoji) \(line)")
#endif

        // 2. os.log 输出（系统日志，可用 Console.app / log show 查看）。
        //    DEBUG 全量；Release 只留 error 与关键链路模块——issue #128 真因是
        //    数据目录断链，日志文件与数据目录同路径、同样写不进，os_log 是
        //    Helper 侧唯一能留痕的渠道，不能随文件一起消失。
#if DEBUG
        os_log("%{public}@", log: Self.oslog, type: level.osLogType(), line)
#else
        if level == .error || Self.releasePersistedModules.contains(module) {
            os_log("%{public}@", log: Self.oslog, type: level.osLogType(), line)
        }
#endif

        // 3. 文件持久化：Release 模式下只保留 error 级别，用于排查用户问题。
        //    例外是 `releasePersistedModules`：`.startup` 整条链全项目只有 4 处
        //    调用（启动/注册/修复），它的 info 正是「后台服务起不来」的唯一线索。
        //    2026-10-19 的 4099 故障里，registration status 与 bootstrap 各步骤
        //    全被这条规则砍掉，只剩 5 条 4099，无法判断 repair 走到哪一步。
        //    `.performance` 只供 InteractionPerformanceLog 使用，自动摘要每进程最多一分钟一条。
        #if !DEBUG
        guard level == .error || Self.releasePersistedModules.contains(module) else { return }
        #endif
        writeToFile(line)
    }

    /// Release 构建里除 `.error` 之外仍然落盘的模块（低频关键链路）。
    private static let releasePersistedModules: Set<AppLogModule> = [.startup, .performance, .directConnect, .screenSaver]

    /// 等已入队的文件写入全部落盘。只给「写完日志立刻 exit」的路径用
    /// （例如 Helper 拿不到单实例锁）：文件写入走异步队列，不等就退出会丢最后几行。
    static func flushPendingWrites() {
        shared.queue.sync {}
    }

    // MARK: - 格式化元数据

    private func formatMetadata(_ metadata: [String: Any]?) -> String {
        guard let meta = metadata, !meta.isEmpty else { return "" }
        let parts = meta.map { key, val in "\(key)=\(val)" }
        return " | \(parts.joined(separator: ", "))"
    }

    // MARK: - 文件写入（带大小限制）

    /// 文件写入队列积压上限；日志 IO 异常卡住时丢弃新行，防止队列无限堆积
    /// 并把主线程日志调用拖死（实测出现过日志器整段停摆 15 分钟）。
    private let writeBacklogLimit = 2000
    private let writeBacklogLock = NSLock()
    private var pendingFileWrites = 0

    private func writeToFile(_ line: String) {
        guard let url = logFileURL else { return }
        writeBacklogLock.lock()
        guard pendingFileWrites < writeBacklogLimit else {
            writeBacklogLock.unlock()
            return
        }
        pendingFileWrites += 1
        writeBacklogLock.unlock()
        queue.async { [weak self] in
            defer {
                if let self {
                    self.writeBacklogLock.lock()
                    self.pendingFileWrites -= 1
                    self.writeBacklogLock.unlock()
                }
            }
            guard let self else { return }

            if !FileManager.default.fileExists(atPath: url.path) {
                // 新建文件，写 UTF-8 BOM 方便文本编辑器识别
                let bomData = Data([0xEF, 0xBB, 0xBF])
                try? bomData.write(to: url, options: .atomic)
            }

            // 检查文件大小，超限则截断
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? UInt64, size > self.maxLogFileSize {
                do {
                    // 读取后半部分（保留最近日志）。
                    // 截断点必须回退到换行之后，否则会在文件头留下半个 UTF-8 汉字 /
                    // 半行，之后任何文本工具读取都会报非法字节。
                    var currentData = try Data(contentsOf: url)
                    if currentData.count > 3, currentData.prefix(3) == Data([0xEF, 0xBB, 0xBF]) {
                        currentData = currentData.dropFirst(3)
                    }
                    let keepRange = currentData.count / 2
                    var tail = currentData.subdata(in: keepRange..<currentData.count)
                    if let firstNewline = tail.firstIndex(of: 0x0A) {
                        tail = tail.subdata(in: tail.index(after: firstNewline)..<tail.endIndex)
                    }
                    // 保险：若切完仍不是合法 UTF-8，逐个换行往后找（最多 4 次）。
                    var attempts = 0
                    while !tail.isEmpty,
                          String(data: tail, encoding: .utf8) == nil,
                          attempts < 4 {
                        guard let next = tail.firstIndex(of: 0x0A) else { break }
                        tail = tail.subdata(in: tail.index(after: next)..<tail.endIndex)
                        attempts += 1
                    }
                    let headerStr = "--- LOG TRUNCATED at \(ISO8601DateFormatter().string(from: Date())) ---\n"
                    let headerData = (headerStr.data(using: .utf8) ?? Data()) + tail
                    try headerData.write(to: url, options: .atomic)
                } catch {
                    // 截断失败则直接清空重建
                    try? "".write(to: url, atomically: true, encoding: .utf8)
                }
            }

            let entry = line + "\n"
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                if let entryData = entry.data(using: .utf8) {
                    handle.write(entryData)
                }
                try? handle.close()
            } else {
                // 文件不存在，创建新文件
                try? entry.write(to: url, atomically: true, encoding: .utf8)
            }

#if DEBUG
            // Debug 模式下同步 flush 确保立即可见
            fflush(stderr)
#endif
        }
    }

    // MARK: - 公开查询接口

    /// 读取全部日志内容（字符串）
    static func readAllLogs() -> String {
        guard let url = shared.logFileURL else { return "" }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    /// 读取最近 N 行日志
    static func recentLogs(lineCount: Int = 200) -> String {
        let all = readAllLogs()
        let lines = all.components(separatedBy: "\n").filter { !$0.isEmpty }
        let start = max(0, lines.count - lineCount)
        return Array(lines[start...]).joined(separator: "\n")
    }

    /// 搜索包含关键字的日志行
    static func searchLogs(keyword: String, limit: Int = 100) -> String {
        let all = readAllLogs()
        return all
            .components(separatedBy: "\n")
            .filter { $0.localizedCaseInsensitiveContains(keyword) }
            .suffix(limit)
            .joined(separator: "\n")
    }

    /// 清空日志文件
    static func clearLogs() {
        guard let url = shared.logFileURL else { return }
        try? "".write(to: url, atomically: true, encoding: .utf8)
        AppLogger.info(.general, "日志已清空")
    }

    /// 返回日志文件 URL（供外部访问/分享）
    static func logFileURL() -> URL? {
        return shared.logFileURL
    }

    // MARK: - 导出日志到桌面

    /// 把全部诊断日志聚合到桌面一个文件（App 运行日志、扩展、退出诊断、CLI、
    /// 扩展守护、烘焙失败现场、系统崩溃/挂死报告），渲染器日志逐屏并入同一文件。
    ///
    /// 契约：任一来源缺失/不可读/为空时写入一行「[跳过] 原因」并继续，
    /// 绝不因为某一段缺失让整个导出失败。每段只保留尾部 N KiB。
    /// 无任何可读日志时返回 nil。
    static func exportLogToDesktop() throws -> URL? {
        InteractionPerformanceLog.flushForExport()
        flushPendingWrites()
        let fm = FileManager.default
        let desktop = fm.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())

        var destination = desktop.appendingPathComponent("WaifuX-AllLogs-\(stamp).log")
        var sequence = 1
        while fm.fileExists(atPath: destination.path) {
            destination = desktop.appendingPathComponent("WaifuX-AllLogs-\(stamp)-\(sequence).log")
            sequence += 1
        }

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        var header = "WaifuX 诊断日志\n"
        header += "导出时间: \(Date())\n"
        header += "版本: \(version)\n"
        header += "系统: \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
        header += "说明: 以下为各日志来源的尾部片段；系统崩溃/挂死报告（.ips/.diag）已并入 SYSTEM DIAGNOSTIC REPORTS 段。\n"
        try header.write(to: destination, atomically: true, encoding: .utf8)

        var readableSegments = 0

        if let sourceURL = shared.logFileURL {
            readableSegments += appendLogSegment(
                "APP RUNTIME LOG", from: sourceURL, maxBytes: 1024 * 1024, to: destination
            )
        } else {
            appendSkipped("APP RUNTIME LOG", reason: "日志路径不可用", to: destination)
        }

        // 锁屏视频由独立的 Wallpaper Extension 播放。主 App 的日志没有
        // reader 循环、解码失败和 WallpaperAgent update，诊断时需要同一份导出。
        if let container = fm.containerURL(forSecurityApplicationGroupIdentifier: "group.com.waifux.app") {
            readableSegments += appendLogSegment(
                "WALLPAPER EXTENSION LOG",
                from: container.appendingPathComponent("waifux-extension.log"),
                maxBytes: 1024 * 1024,
                to: destination
            )
        } else {
            appendSkipped("WALLPAPER EXTENSION LOG", reason: "App Group 容器不可用", to: destination)
        }
        readableSegments += appendLogSegment(
            "WALLPAPER EXTENSION LOG (fallback)",
            from: URL(fileURLWithPath: "/tmp/waifux-extension.log"),
            maxBytes: 512 * 1024,
            to: destination
        )

        // 退出/信号诊断（崩溃、异常退出时才有内容）
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        readableSegments += appendLogSegment(
            "EXIT DIAGNOSTICS",
            from: appSupport?.appendingPathComponent("WaifuX/waifux-exit.log"),
            maxBytes: 256 * 1024,
            to: destination
        )

        // 系统诊断报告（崩溃 / 挂死 / CPU 超限 / web daemon 异常）：只有系统侧
        // 留痕的故障（启动期挂死、Helper 被杀）靠这段定案，与自有日志合并导出。
        readableSegments += appendSystemDiagnosticReports(to: destination)

        // 「无法与帮助程序通信」光看日志定不了案（2026-11-01：只有 4097，看不出
        // Helper 是起不来、被锁挡住还是旧进程在拒连），要现场的 launchd 与进程状态。
        readableSegments += appendHelperState(to: destination)

        // 屏保组件与 legacyScreenSaver 宿主状态（排查 macOS 14/15 legacyScreenSaver 占用异常）。
        readableSegments += appendScreenSaverState(to: destination)

        // Web 壁纸 daemon（主 App 未启用沙盒，/tmp 可直接读取）
        readableSegments += appendLogSegment(
            "WEB RENDERER DAEMON",
            from: URL(fileURLWithPath: "/tmp/wallpaperengine-cli-debug.log"),
            maxBytes: 512 * 1024,
            to: destination
        )
        readableSegments += appendLogSegment(
            "WEB RENDERER DAEMON OUTPUT",
            from: URL(fileURLWithPath: "/tmp/wallpaperengine-cli-daemon.log"),
            maxBytes: 256 * 1024,
            to: destination
        )
        readableSegments += appendLogSegment(
            "WALLPAPER EXTENSION KEEPER",
            from: fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/WaifuXKeeper.log"),
            maxBytes: 256 * 1024,
            to: destination
        )

        // 推送到手机：配对握手诊断 + 推送服务端输出（MobilePushService 落盘副本）
        readableSegments += appendLogSegment(
            "MOBILE PUSH PAIRING DEBUG",
            from: fm.homeDirectoryForCurrentUser.appendingPathComponent(".waifux/pair-debug.log"),
            maxBytes: 256 * 1024,
            to: destination
        )
        readableSegments += appendLogSegment(
            "MOBILE PUSH SERVER",
            from: fm.homeDirectoryForCurrentUser.appendingPathComponent(".waifux/pair-server-client.log"),
            maxBytes: 512 * 1024,
            to: destination
        )

        // 最近的烘焙失败现场（按修改时间取前 3 份）
        if let tmpFiles = try? fm.contentsOfDirectory(
            at: fm.temporaryDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            let bakeLogs = tmpFiles
                .filter {
                    $0.lastPathComponent.hasPrefix("waifux-wallpaper-wgpu-bake-")
                        && $0.pathExtension == "log"
                }
                .sorted { lhs, rhs in
                    let left = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                        .contentModificationDate ?? .distantPast
                    let right = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                        .contentModificationDate ?? .distantPast
                    return left > right
                }
                .prefix(3)
            for (index, url) in bakeLogs.enumerated() {
                readableSegments += appendLogSegment(
                    "SCENE BAKE #\(index + 1) (\(url.lastPathComponent))",
                    from: url,
                    maxBytes: 256 * 1024,
                    to: destination
                )
            }
        }

        // wgpu 渲染器自身的 stdout/stderr 落在 Caches/com.waifux.wallpaperengine/renderer-logs
        // （每屏一个文件，GPU init 失败/panic/事件循环异常只在这里）。逐屏并入主文件，
        // 保证「全部日志」一次导出就是单个产物；wgpu 内部问题才能随导出送达。
        // 最多取 6 个文件（常见 1–3 屏，留出历史屏位），避免多屏时把导出文件撑大。
        // 测试钩子：WAIFUX_RENDERER_LOG_DIR 可把目录指到 fixture，生产环境不设置时走 Caches。
        let rendererLogs: URL?
        if let overridePath = getenv("WAIFUX_RENDERER_LOG_DIR"), strlen(overridePath) > 0 {
            rendererLogs = URL(fileURLWithPath: String(cString: overridePath), isDirectory: true)
        } else if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            rendererLogs = caches.appendingPathComponent(
                "com.waifux.wallpaperengine/renderer-logs", isDirectory: true)
        } else {
            rendererLogs = nil
        }
        if let rendererLogs,
           fm.fileExists(atPath: rendererLogs.path),
           let rendererFiles = try? fm.contentsOfDirectory(
               at: rendererLogs,
               includingPropertiesForKeys: nil,
               options: [.skipsHiddenFiles]
           ) {
            let logs = rendererFiles
                .filter { $0.pathExtension == "log" }
                // 优先取最近写过的屏（诊断价值最高）；同一时间戳再按 screen 数字稳定排序，
                // 避免字典序把 screen-10 排到 screen-2 前面。
                .sorted { lhs, rhs in
                    let left = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                        .contentModificationDate ?? .distantPast
                    let right = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                        .contentModificationDate ?? .distantPast
                    if left != right { return left > right }
                    return lhs.lastPathComponent.compare(rhs.lastPathComponent, options: .numeric) == .orderedAscending
                }
                .prefix(6)
            for url in logs {
                readableSegments += appendLogSegment(
                    "RENDERER \(url.lastPathComponent)",
                    from: url,
                    maxBytes: 512 * 1024,
                    to: destination
                )
            }
        }

        guard readableSegments > 0 else {
            try? fm.removeItem(at: destination)
            return nil
        }
        AppLogger.info(.general, "全部日志已导出到桌面", metadata: [
            "path": destination.path,
            "segments": String(readableSegments)
        ])
        return destination
    }

    // MARK: - 系统诊断报告（.ips / .diag）合并

    /// 只收本软件家族进程的系统报告；系统进程（textunderstandingd 等）一律不收。
    private static let diagnosticProcessPrefixes = [
        "WaifuX", "waifux", "wallpaper-wgpu", "wallpaperengine-cli", "dxc", "ffmpeg",
    ]

    /// 通用运行时（内嵌 `.NET` 宿主 `dotnet`）的系统报告文件名不含 `WaifuX`，
    /// 需要读文件头确认归属 WaifuXSteamService / WaifuX，避免混入用户本机其它 dotnet 报告。
    private static let sharedRuntimeDiagnosticPrefixes = [
        "dotnet-", "dotnet_", "dotnet.",
    ]

    private static let diagnosticReportExtensions: Set<String> = [
        "ips", "diag", "crash", "hang", "spin",
    ]

    static func shouldIncludeDiagnosticReport(url: URL) -> Bool {
        guard diagnosticReportExtensions.contains(url.pathExtension.lowercased()) else { return false }
        let name = url.lastPathComponent
        if diagnosticProcessPrefixes.contains(where: { name.hasPrefix($0) }) {
            return true
        }
        guard sharedRuntimeDiagnosticPrefixes.contains(where: { name.hasPrefix($0) }) else {
            return false
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let headData = handle.readData(ofLength: 16 * 1024)
        guard !headData.isEmpty else { return false }
        return isWaifuXOwnedDiagnosticContent(String(decoding: headData, as: UTF8.self))
    }

    static func isWaifuXOwnedDiagnosticContent(_ content: String) -> Bool {
        content.localizedCaseInsensitiveContains("WaifuXSteamService")
            || content.localizedCaseInsensitiveContains("WaifuX.app")
            || content.localizedCaseInsensitiveContains("WaifuXHelper")
            || content.localizedCaseInsensitiveContains("/build/SteamService/")
    }

    /// 报告目录：用户级为主，系统级兜底（个别报告落在 /Library）；
    /// 各自的 Retired 子目录是系统轮转走的旧报告，一并扫描。
    /// 测试钩子：WAIFUX_DIAGNOSTIC_REPORT_DIRS 可用 ":" 分隔指到 fixture 目录，
    /// 每个指定目录同样附带其 Retired 子目录，与生产语义一致。
    private static func diagnosticReportDirectories() -> [URL] {
        let bases: [URL]
        if let override = getenv("WAIFUX_DIAGNOSTIC_REPORT_DIRS"), strlen(override) > 0 {
            bases = String(cString: override).split(separator: ":").map {
                URL(fileURLWithPath: String($0), isDirectory: true)
            }
        } else {
            let fm = FileManager.default
            bases = [
                fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true),
                URL(fileURLWithPath: "/Library/Logs/DiagnosticReports", isDirectory: true),
            ]
        }
        return bases.flatMap { [$0, $0.appendingPathComponent("Retired", isDirectory: true)] }
    }

    /// 把最近的系统诊断报告并入导出：按修改时间取最新 12 份、14 天内，
    /// 单份尾部 192KiB（.ips 的栈与 Binary Images 在尾部），总量封顶 1.5MiB。
    /// 每份先写一行摘要（bug_type / 版本 / 进程路径），再附原文，
    /// 任一目录不可读时写一行说明并继续，不影响其余段。
    private static func appendSystemDiagnosticReports(to destination: URL) -> Int {
        let title = "SYSTEM DIAGNOSTIC REPORTS"
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-14 * 24 * 3600)
        var candidates: [(url: URL, modified: Date)] = []
        var scannedDirs = 0
        for dir in diagnosticReportDirectories() {
            guard let files = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            scannedDirs += 1
            for url in files {
                guard shouldIncludeDiagnosticReport(url: url) else { continue }
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                guard modified >= cutoff else { continue }
                candidates.append((url, modified))
            }
        }
        guard scannedDirs > 0 else {
            appendSkipped(title, reason: "诊断报告目录不可读", to: destination)
            return 0
        }
        let recent = candidates.sorted { $0.modified > $1.modified }.prefix(12)
        guard !recent.isEmpty else {
            appendSkipped(title, reason: "近 14 天无本软件进程的系统诊断报告（属正常状态）", to: destination)
            return 0
        }
        guard let output = try? FileHandle(forWritingTo: destination) else { return 0 }
        defer { try? output.close() }
        output.seekToEndOfFile()
        let formatter = ISO8601DateFormatter()
        output.write(Data("\n--- \(title) (最近 \(recent.count) 份 / 14 天内) ---\n".utf8))
        var written = 0
        var budget = 1_572_864
        for (url, modified) in recent {
            guard budget > 0, let input = try? FileHandle(forReadingFrom: url) else { continue }
            let size = input.seekToEndOfFile()
            let take = Int(min(size, 192 * 1024, UInt64(budget)))
            input.seek(toFileOffset: size - UInt64(take))
            let data = input.readData(ofLength: take)
            try? input.close()
            guard !data.isEmpty else { continue }
            // .ips 首行是 JSON 头（app_name/bug_type/版本），.diag 顶部含 Event/CPU 摘要；
            // 只读前 4KiB 提取摘要，避免大报告整文件加载或截尾后丢掉顶部信息。
            var summary = ""
            if let headHandle = try? FileHandle(forReadingFrom: url) {
                let headData = headHandle.readData(ofLength: 4096)
                try? headHandle.close()
                let head = String(decoding: headData, as: UTF8.self)
                if let firstLine = head.split(separator: "\n", maxSplits: 1).first,
                   let headerData = firstLine.data(using: .utf8),
                   let json = (try? JSONSerialization.jsonObject(with: headerData)) as? [String: Any] {
                    let bugType = json["bug_type"] as? String ?? "?"
                    let appVersion = json["app_version"] as? String ?? "?"
                    summary = " bug_type=\(bugType) app_version=\(appVersion)"
                } else {
                    let lines = head.split(separator: "\n", omittingEmptySubsequences: true)
                    let eventLine = lines.first(where: { $0.hasPrefix("Event:") })
                        .map { String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
                    let cpuLine = lines.first(where: { $0.hasPrefix("CPU:") })
                        .map { String($0.dropFirst(4)).trimmingCharacters(in: .whitespaces) }
                    if let eventLine, !eventLine.isEmpty { summary += " event=\(eventLine)" }
                    if let cpuLine, !cpuLine.isEmpty { summary += " cpu=\(cpuLine)" }
                }
            }
            let header = "\n[REPORT] \(url.lastPathComponent) modified=\(formatter.string(from: modified))\(summary)\n来源: \(url.path)\n"
            output.write(Data(header.utf8))
            output.write(data)
            if data.last != 0x0A { output.write(Data("\n".utf8)) }
            budget -= data.count
            written += 1
        }
        return written > 0 ? 1 : 0
    }

    /// 追加一段日志尾部；返回是否读取到内容。
    @discardableResult
    private static func appendLogSegment(_ title: String, from url: URL?, maxBytes: UInt64, to destination: URL) -> Int {
        guard let url else {
            appendSkipped(title, reason: "路径不可用", to: destination)
            return 0
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            appendSkipped(title, reason: "文件不存在", to: destination)
            return 0
        }
        guard let input = try? FileHandle(forReadingFrom: url) else {
            appendSkipped(title, reason: "不可读", to: destination)
            return 0
        }
        defer { try? input.close() }
        let end = input.seekToEndOfFile()
        guard end > 0 else {
            appendSkipped(title, reason: "空文件", to: destination)
            return 0
        }
        input.seek(toFileOffset: end > maxBytes ? end - maxBytes : 0)
        let data = input.readData(ofLength: Int(min(end, maxBytes)))
        guard !data.isEmpty, let output = try? FileHandle(forWritingTo: destination) else {
            appendSkipped(title, reason: "读取失败", to: destination)
            return 0
        }
        defer { try? output.close() }
        output.seekToEndOfFile()
        let segmentHeader = "\n--- \(title) (last \(maxBytes / 1024) KiB) ---\n来源: \(url.path)\n"
        output.write(Data(segmentHeader.utf8))
        output.write(Data(String(decoding: data, as: UTF8.self).utf8))
        return 1
    }

    /// 追加 Helper 现场：全部 WaifuXHelper 进程（谁持锁）+ launchd job 状态。返回是否写入了内容。
    private static func appendHelperState(to destination: URL) -> Int {
        let title = "BACKGROUND HELPER STATE"
        let lockPath = BackgroundAgentWire.productionLockFileURL.path
        let formatter = ISO8601DateFormatter()
        var text = "\n--- \(title) ---\n锁文件: \(lockPath)\n"
        let helpers = BackgroundChildProcessCleanup.helperProcesses(lockPath: lockPath)
        if helpers.isEmpty {
            text += "WaifuXHelper 进程: 无\n"
        } else {
            for helper in helpers {
                let started = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(helper.child.startedSeconds)))
                text += "WaifuXHelper pid=\(helper.child.pid) started=\(started) holdsLock=\(helper.holdsLock) path=\(helper.path)\n"
            }
        }
        let steamProcesses = BackgroundChildProcessCleanup.steamServiceProcesses()
        if steamProcesses.isEmpty {
            text += "WaifuXSteamService 进程: 无\n"
        } else {
            for proc in steamProcesses {
                let started = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(proc.child.startedSeconds)))
                let orphanTag = proc.parentPID == 1 ? " orphan=true" : ""
                text += "WaifuXSteamService pid=\(proc.child.pid) ppid=\(proc.parentPID) started=\(started)\(orphanTag) path=\(proc.path)\n"
            }
        }
        var inspectPIDs = Set<Int32>()
        for helper in helpers {
            inspectPIDs.insert(helper.child.pid)
            for child in BackgroundChildProcessCleanup.snapshot(rootPID: helper.child.pid) {
                inspectPIDs.insert(child.pid)
            }
        }
        for proc in steamProcesses {
            inspectPIDs.insert(proc.child.pid)
        }
        if !inspectPIDs.isEmpty {
            let pidArg = inspectPIDs.sorted().map(String.init).joined(separator: ",")
            text += "\n$ ps -o pid,ppid,%cpu,etime,rss,command -p \(pidArg)\n"
            text += captureCommand("/bin/ps", ["-o", "pid,ppid,%cpu,etime,rss,command", "-p", pidArg], timeout: 3, maxBytes: 64 * 1024).report
        }
        // 默认注册与「修复后台服务」换上的备用注册都打出来：哪一份在用、哪一份 spawn failed 一眼可见。
        for jobLabel in [BackgroundAgentWire.bundleIdentifier, BackgroundAgentWire.relinkedLabel] {
            let label = "gui/\(getuid())/\(jobLabel)"
            text += "\n$ launchctl print \(label)\n"
            text += captureCommand("/bin/launchctl", ["print", label], timeout: 3, maxBytes: 64 * 1024).report
        }
        guard let output = try? FileHandle(forWritingTo: destination) else { return 0 }
        defer { try? output.close() }
        output.seekToEndOfFile()
        output.write(Data(text.utf8))
        return 1
    }

    /// 宿主可加载其他组件，单独列出 WaifuX 自己的生命周期证据。
    private static func appendScreenSaverState(to destination: URL) -> Int {
        let text = SaverDiagnostics.summary(home: FileManager.default.homeDirectoryForCurrentUser, uid: getuid()) {
            captureCommand($0, $1, timeout: 3, maxBytes: 512 * 1024, includeErrors: false)
        }
        guard let output = try? FileHandle(forWritingTo: destination) else { return 0 }
        defer { try? output.close() }
        output.seekToEndOfFile()
        output.write(Data(text.utf8))
        return 1
    }

    /// 匿名临时文件避免管道堵塞及留下原始诊断。超时后不再无期限 waitUntilExit。
    private static func captureCommand(_ executable: String, _ arguments: [String], timeout: TimeInterval,
                                       maxBytes: Int, includeErrors: Bool = true) -> DiagnosticCapture {
        guard let file = tmpfile() else { return .failed }
        defer { fclose(file) }
        let handle = FileHandle(fileDescriptor: fileno(file), closeOnDealloc: false)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = handle
        process.standardError = includeErrors ? handle : FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
            guard done.wait(timeout: .now() + timeout) == .success else {
                if process.isRunning { process.terminate() }
                return .timedOut
            }
            try handle.seek(toOffset: 0)
            let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
            return .finished(data.prefix(maxBytes), status: process.terminationStatus, truncated: data.count > maxBytes)
        } catch { return .failed }
    }

    private static func appendSkipped(_ title: String, reason: String, to destination: URL) {
        guard let output = try? FileHandle(forWritingTo: destination) else { return }
        defer { try? output.close() }
        output.seekToEndOfFile()
        output.write(Data("\n--- \(title) ---\n[跳过] \(reason)\n".utf8))
    }
}

// MARK: - 只读诊断

private enum DiagnosticCapture {
    case failed, timedOut
    case finished(Data, status: Int32, truncated: Bool)

    /// 旧的 Helper 段保留工具输出；屏保段只处理成功且完整的记录。
    var report: String {
        switch self {
        case .failed: return "[跳过] 采集失败\n"
        case .timedOut: return "[跳过] 采集超时\n"
        case let .finished(data, status, truncated):
            return String(decoding: data, as: UTF8.self) + "\n[exit \(status)\(truncated ? ", 截断" : "")]\n"
        }
    }

    var complete: String? {
        guard case let .finished(data, 0, false) = self,
              data.isEmpty || data.last == 10 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

private enum SaverDiagnostics {
    static let identifier = "com.waifux.app.screensaver"

    static func summary(home: URL, uid: uid_t, capture: (String, [String]) -> DiagnosticCapture) -> String {
        let directory = home.appendingPathComponent("Library/Screen Savers")
        let config = home.appendingPathComponent("Library/Application Support/WaifuX/screensaver.json")
        let ps = capture("/bin/ps", ["-xww", "-U", String(uid), "-o", "uid=", "-o", "pid=",
                                     "-o", "%cpu=", "-o", "rss=", "-o", "comm="])
        let predicate = "subsystem == \"\(identifier)\" AND category == \"Lifecycle\""
        let log = capture("/usr/bin/log", ["show", "--last", "1h", "--style", "ndjson", "--predicate", predicate])
        return """

        --- SCREEN SAVER STATE ---
        用户目录 WaifuX .saver: \(installed(in: directory))
        配置: \(configuration(at: config))
        本用户屏保宿主（不代表已加载 WaifuX）: \(hosts(ps.complete, uid: uid))
        WaifuX 组件事件（近 1 小时，最多 32 条）: \(events(log.complete))

        """
    }

    /// 仅从普通文件读取。屏保配置与 Info.plist 都有硬上限，不跟随文件链接。
    private static func read(_ url: URL) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(errno == ENOENT ? .fileReadNoSuchFile : .fileReadUnknown) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw CocoaError(.fileReadUnknown)
        }
        let limit = 64 * 1024
        guard info.st_size <= limit else { throw CocoaError(.fileReadTooLarge) }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        return data
    }

    private static func installed(in directory: URL) -> String {
        let items: [URL]
        do {
            items = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey], options: .skipsHiddenFiles)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile { return "无" }
        catch { return "未知" }
        var builds: [String] = []
        var incomplete = false
        let savers = items.filter { $0.pathExtension.lowercased() == "saver" }
        for item in savers.prefix(32) {
            guard (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { continue }
            guard let data = try? read(item.appendingPathComponent("Contents/Info.plist")),
                  let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { incomplete = true; continue }
            guard info["CFBundleIdentifier"] as? String == identifier else { continue }
            let build = info["CFBundleVersion"] as? String ?? ""
            builds.append(build.wholeMatch(of: #/[0-9]{1,10}(?:\.[0-9]{1,10}){0,2}/#) == nil ? "未知" : build)
        }
        incomplete = incomplete || savers.count > 32
        guard !builds.isEmpty else { return incomplete ? "未知" : "无" }
        return "id=\(identifier) build=\(builds.sorted().joined(separator: ","))" + (incomplete ? "（未完整检查）" : "")
    }

    private struct Configuration: Decodable {
        enum Kind: String, Decodable { case video, image }
        struct Entry: Decodable { let kind: Kind }
        let version: Int
        let kind: Kind
        let renderPath: String
        let followsDesktopWallpaper: Bool?
        let wallpaperByDisplay: [String: Entry]?
    }

    private static func configuration(at url: URL) -> String {
        do {
            let data = try read(url)
            guard !data.isEmpty else { return "空文件" }
            let config = try JSONDecoder().decode(Configuration.self, from: data)
            guard config.version == 1 else { return "版本不支持" }
            guard !config.renderPath.isEmpty else { return "损坏" }
            return "version=1 kind=\(config.kind.rawValue) follow=\(config.followsDesktopWallpaper ?? true) displays=\(config.wallpaperByDisplay?.count ?? 0)"
        } catch CocoaError.fileReadNoSuchFile { return "缺失" }
        catch CocoaError.fileReadTooLarge { return "超出上限" }
        catch is DecodingError { return "损坏" }
        catch { return "不可读" }
    }

    private static func hosts(_ text: String?, uid: uid_t) -> String {
        guard let text, !text.isEmpty else { return "未知" }
        var rows: [String] = []
        var sawUser = false
        for line in text.split(separator: "\n") {
            let fields = line.split(maxSplits: 4, whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count == 5, let owner = uid_t(fields[0]) else { return "未知" }
            guard owner == uid else { continue }
            sawUser = true
            let comm = fields[4]
            let name = comm.hasPrefix("/") ? (comm.split(separator: "/", omittingEmptySubsequences: false).last ?? comm) : comm
            guard name == "legacyScreenSaver" || name == "ScreenSaverEngine" else { continue }
            guard let pid = Int32(fields[1]), pid > 0, let cpu = Double(fields[2]), cpu.isFinite, cpu >= 0,
                  let rss = UInt64(fields[3]) else { return "未知" }
            rows.append("\(name) pid=\(pid) cpu%=\(cpu) rssKiB=\(rss)")
        }
        guard sawUser else { return "未知" }
        return rows.isEmpty ? "无" : "\(rows.count)\n  " + rows.prefix(16).joined(separator: "\n  ")
    }

    private struct Record: Decodable {
        let subsystem, category, timestamp, eventMessage: String
        let processID: Int32
    }

    /// 结构化日志逐条校验，不复制工具的原始行、进程路径或其他字段。
    private static func events(_ text: String?) -> String {
        guard let text else { return "未知" }
        var rows: [String] = []
        let decoder = JSONDecoder()
        for line in text.split(separator: "\n") {
            guard let record = try? decoder.decode(Record.self, from: Data(line.utf8)),
                  record.subsystem == identifier, record.category == "Lifecycle", record.processID > 0,
                  record.timestamp.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{1,9}[+-][0-9]{4}/#) != nil,
                  let message = record.eventMessage.wholeMatch(of: #/WXSS pid=([1-9][0-9]{0,9}) event=(start|video|image|suspend|resume|dismiss|stop)/#),
                  Int32(message.1) == record.processID else { continue }
            rows.append("\(record.timestamp) WXSS pid=\(record.processID) event=\(message.2)")
        }
        if rows.isEmpty { return text.isEmpty ? "未见事件" : "未知（无可验证事件）" }
        return "\n  " + rows.suffix(32).joined(separator: "\n  ")
    }
}

// MARK: - repeatForever 动画存活追踪器（诊断后台 CPU 空转）
/// 可常驻的动画组件在 onAppear/onDisappear 进出注册表；
/// 心跳每 20s 检查一次，存活清单有变化才立即打点，无变化每 15 分钟提醒一次，
/// 用于对照 sample 定位常驻空转来源（避免心跳刷屏淹没真实错误）。
final class RepeatForeverAnimationTracker: @unchecked Sendable {
    static let shared = RepeatForeverAnimationTracker()

    private let lock = NSLock()
    private var alive: [String: Int] = [:]
    private var heartbeatTimer: Timer?
    private var lastHeartbeatSignature: String?
    private var lastHeartbeatReminderAt = Date()

    func enter(_ tag: String) {
        lock.lock()
        alive[tag, default: 0] += 1
        let count = alive[tag] ?? 0
        lock.unlock()
        // 动画进出是高频状态信号（骨架屏每次进出都会触发，实测成对刷了两千多行）。
        // 保留 error 级（Release 也落文件，崩溃/振荡排查需要），但按 tag 节流。
        AppLogger.throttled(.error, .general, key: "anim.enter.\(tag)", interval: 5,
                            "[AnimTracker] enter \(tag) | alive=\(count)")
    }

    func exit(_ tag: String) {
        lock.lock()
        let count = max(0, (alive[tag] ?? 1) - 1)
        if count == 0 { alive[tag] = nil } else { alive[tag] = count }
        lock.unlock()
        AppLogger.throttled(.error, .general, key: "anim.exit.\(tag)", interval: 5,
                            "[AnimTracker] exit \(tag) | alive=\(count)")
    }

    func startHeartbeat() {
        guard heartbeatTimer == nil else { return }
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            let snapshot = self.alive
            self.lock.unlock()
            let names = snapshot.map { "\($0.key)x\($0.value)" }.sorted().joined(separator: ",")
            let signature = snapshot.isEmpty ? "none" : names
            let now = Date()
            if signature != self.lastHeartbeatSignature {
                AppLogger.error(.general, "[AnimTracker] heartbeat alive=\(signature)")
                self.lastHeartbeatSignature = signature
                self.lastHeartbeatReminderAt = now
            } else if !snapshot.isEmpty,
                      now.timeIntervalSince(self.lastHeartbeatReminderAt) >= 900 {
                AppLogger.error(.general, "[AnimTracker] heartbeat unchanged ≥15m alive=\(signature)")
                self.lastHeartbeatReminderAt = now
            }
        }
    }
}
