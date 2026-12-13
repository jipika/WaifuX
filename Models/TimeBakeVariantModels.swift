import Foundation

/// 单个时间区间（当天分钟数 `0..<1440`）。
/// `startMinute < endMinute` 表示常规区间 `[start, end)`；
/// `startMinute > endMinute` 表示跨午夜区间 `[start, 1440) ∪ [0, end)`；
/// `startMinute == endMinute` 表示覆盖全天 24 小时。
struct TimeMinuteRange: Codable, Hashable, Sendable {
    var startMinute: Int
    var endMinute: Int

    init(startMinute: Int, endMinute: Int) {
        self.startMinute = Self.normalizedMinute(startMinute)
        self.endMinute = Self.normalizedMinute(endMinute)
    }

    static func normalizedMinute(_ value: Int) -> Int {
        let mod = value % 1440
        return mod >= 0 ? mod : mod + 1440
    }

    func contains(minuteOfDay: Int) -> Bool {
        let m = Self.normalizedMinute(minuteOfDay)
        if startMinute == endMinute { return true }
        if startMinute < endMinute {
            return m >= startMinute && m < endMinute
        }
        return m >= startMinute || m < endMinute
    }

    /// 区间中点（用于无显式采样点时的代表时刻）。
    var midpointMinute: Int {
        if startMinute == endMinute { return startMinute }
        let span = startMinute < endMinute
            ? (endMinute - startMinute)
            : (1440 - startMinute + endMinute)
        return Self.normalizedMinute(startMinute + span / 2)
    }

    var displayLabel: String {
        "\(TimeBakeClockFormatter.hhmm(forMinuteOfDay: startMinute))–\(TimeBakeClockFormatter.hhmm(forMinuteOfDay: endMinute))"
    }
}

/// 时刻格式化与解析工具（24 小时制 `HH:MM`）。
enum TimeBakeClockFormatter {
    static func hhmm(forMinuteOfDay minute: Int) -> String {
        let m = TimeMinuteRange.normalizedMinute(minute)
        return String(format: "%02d:%02d", m / 60, m % 60)
    }

    static func parseHHMM(_ text: String) -> Int? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard parts.count == 2 || parts.count == 3,
              let h = Int(parts[0]),
              let m = Int(parts[1]),
              (0..<24).contains(h),
              (0..<60).contains(m) else {
            return nil
        }
        return h * 60 + m
    }

    static func minuteOfDay(from date: Date, calendar: Calendar = .current) -> Int {
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        return (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
    }

    static func circularDistanceMinutes(_ a: Int, _ b: Int) -> Int {
        let ma = TimeMinuteRange.normalizedMinute(a)
        let mb = TimeMinuteRange.normalizedMinute(b)
        let diff = abs(ma - mb)
        return min(diff, 1440 - diff)
    }
}

/// 单壁纸时间变体策略模式。
enum TimeBakeMode: String, Codable, Hashable, Sendable, CaseIterable {
    /// 自动探测（跨时段像素差分聚类，无视觉差异自动退回单烘焙）。
    case auto
    /// 用户显式选择分档（2/4/6/8 档）。
    case custom
    /// 用户显式关闭多时段变体，始终走普通单烘焙。
    case disabled
}

/// 预设时段分档。
enum TimeBakePreset: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case dayNight2
    case fourPhase
    case sixPhase
    case eightPhase

    var id: String { rawValue }

    var slotCount: Int {
        switch self {
        case .dayNight2: return 2
        case .fourPhase: return 4
        case .sixPhase: return 6
        case .eightPhase: return 8
        }
    }

    var localizationKey: String {
        switch self {
        case .dayNight2: return "timeBake.preset.dayNight2"
        case .fourPhase: return "timeBake.preset.fourPhase"
        case .sixPhase: return "timeBake.preset.sixPhase"
        case .eightPhase: return "timeBake.preset.eightPhase"
        }
    }

    func makeInitialVariants() -> [TimeBakeVariant] {
        switch self {
        case .dayNight2:
            return [
                TimeBakeVariant(
                    id: "day",
                    labelKey: "timeBake.slot.day",
                    ranges: [TimeMinuteRange(startMinute: 6 * 60, endMinute: 18 * 60)],
                    sampleMinuteOfDay: 12 * 60
                ),
                TimeBakeVariant(
                    id: "night",
                    labelKey: "timeBake.slot.night",
                    ranges: [TimeMinuteRange(startMinute: 18 * 60, endMinute: 6 * 60)],
                    sampleMinuteOfDay: 23 * 60
                )
            ]
        case .fourPhase:
            return [
                TimeBakeVariant(
                    id: "dawn",
                    labelKey: "timeBake.slot.dawn",
                    ranges: [TimeMinuteRange(startMinute: 5 * 60, endMinute: 8 * 60)],
                    sampleMinuteOfDay: 6 * 60 + 30
                ),
                TimeBakeVariant(
                    id: "day",
                    labelKey: "timeBake.slot.day",
                    ranges: [TimeMinuteRange(startMinute: 8 * 60, endMinute: 16 * 60)],
                    sampleMinuteOfDay: 12 * 60
                ),
                TimeBakeVariant(
                    id: "dusk",
                    labelKey: "timeBake.slot.dusk",
                    ranges: [TimeMinuteRange(startMinute: 16 * 60, endMinute: 19 * 60)],
                    sampleMinuteOfDay: 17 * 60 + 30
                ),
                TimeBakeVariant(
                    id: "night",
                    labelKey: "timeBake.slot.night",
                    ranges: [TimeMinuteRange(startMinute: 19 * 60, endMinute: 5 * 60)],
                    sampleMinuteOfDay: 23 * 60
                )
            ]
        case .sixPhase:
            return (0..<6).map { idx in
                let start = idx * 4 * 60
                let end = (start + 4 * 60) % 1440
                return TimeBakeVariant(
                    id: String(format: "slot_%02d", idx),
                    labelKey: "timeBake.slot.custom",
                    ranges: [TimeMinuteRange(startMinute: start, endMinute: end)],
                    sampleMinuteOfDay: start + 120
                )
            }
        case .eightPhase:
            return (0..<8).map { idx in
                let start = idx * 3 * 60
                let end = (start + 3 * 60) % 1440
                return TimeBakeVariant(
                    id: String(format: "slot_%02d", idx),
                    labelKey: "timeBake.slot.custom",
                    ranges: [TimeMinuteRange(startMinute: start, endMinute: end)],
                    sampleMinuteOfDay: start + 90
                )
            }
        }
    }
}

/// 单个时间变体的烘焙/抽帧状态。
enum TimeBakeVariantState: String, Codable, Hashable, Sendable {
    case pending
    case baking
    case ready
    case failed
}

/// 传递给离线烘焙/抽帧管线的轻量变体规格（含虚拟时间注入点）。
struct TimeBakeVariantSpec: Codable, Hashable, Sendable {
    var variantID: String
    var sampleMinuteOfDay: Int

    var overrideTimeHHMM: String {
        TimeBakeClockFormatter.hhmm(forMinuteOfDay: sampleMinuteOfDay)
    }

    /// 供缓存文件名使用的安全标识符。
    var sanitizedFileToken: String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = variantID.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
        return result.isEmpty ? "default" : result
    }
}

/// 单个壁纸的某一个时间变体（拥有独立 MP4 与独立抽帧封面，互不覆盖）。
struct TimeBakeVariant: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var labelKey: String
    /// 生效时间区间列表（支持跨午夜，亦支持晨昏视觉合并后的非连续双区间）。
    var ranges: [TimeMinuteRange]
    /// 代表烘焙时刻（当天分钟数 `0..<1440`），传入渲染器 `--override-time`。
    var sampleMinuteOfDay: Int
    /// 独立烘焙视频产物（纯静态时间壁纸为 `nil`）。
    var artifact: SceneBakeArtifact?
    /// 独立高清抽帧封面路径（与其它变体隔离，绝不覆写共用封面）。
    var posterPath: String?
    var state: TimeBakeVariantState
    var updatedAt: Date?

    init(
        id: String,
        labelKey: String,
        ranges: [TimeMinuteRange],
        sampleMinuteOfDay: Int,
        artifact: SceneBakeArtifact? = nil,
        posterPath: String? = nil,
        state: TimeBakeVariantState = .pending,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.labelKey = labelKey
        self.ranges = ranges
        self.sampleMinuteOfDay = TimeMinuteRange.normalizedMinute(sampleMinuteOfDay)
        self.artifact = artifact
        self.posterPath = posterPath
        self.state = state
        self.updatedAt = updatedAt
    }

    var spec: TimeBakeVariantSpec {
        TimeBakeVariantSpec(variantID: id, sampleMinuteOfDay: sampleMinuteOfDay)
    }

    /// 老记录偶尔把列表小图写进 posterPath。只能把它用于列表显示。
    var fullFramePosterURL: URL? {
        guard let posterPath, !posterPath.isEmpty else { return nil }
        let url = URL(fileURLWithPath: posterPath)
        return url.lastPathComponent.hasPrefix("list_") ? nil : url
    }

    /// 重烘视频有独立路径，静帧则可能在原路径更新。
    var transitionSourceVersion: String {
        let video = artifact?.videoPath ?? ""
        let baked = artifact?.bakedAt.timeIntervalSinceReferenceDate ?? 0
        let updated = updatedAt?.timeIntervalSinceReferenceDate ?? 0
        return "\(sampleMinuteOfDay)|\(video)|\(baked)|\(posterPath ?? "")|\(updated)"
    }

    func contains(minuteOfDay: Int) -> Bool {
        ranges.contains { $0.contains(minuteOfDay: minuteOfDay) }
    }

    func circularDistanceMinutes(from minuteOfDay: Int) -> Int {
        TimeBakeClockFormatter.circularDistanceMinutes(sampleMinuteOfDay, minuteOfDay)
    }

    var timeRangeSummary: String {
        ranges.map(\.displayLabel).joined(separator: " / ")
    }
}

/// 渲染器 `probe-time` 子命令输出的结构化探针结果（Scene 与 Web 共用同一契约）。
struct TimeBakeProbeReport: Codable, Hashable, Sendable {
    struct Sample: Codable, Hashable, Sendable {
        let time: String
        let minuteOfDay: Int
    }

    let timeDependent: Bool
    let staticSignals: [String]
    let samples: [Sample]
    let clusters: [[Int]]
    let maxPairwiseMAE: Double
}

/// 详情页一次点选（包含主动解锁）。只有最新命令已完成且库已同步时才交还显示权。
struct TimeBakePreviewSelection: Equatable {
    let itemID: String
    let requestID = UUID()
    let lockedID: String?
    var acknowledged = false

    func applying(to bundle: TimeBakeBundle, itemID: String) -> TimeBakeBundle {
        guard self.itemID == itemID, bundle.isEnabledAndActive,
              lockedID.map({ bundle.variant(id: $0) != nil }) ?? true else { return bundle }
        var preview = bundle
        preview.lockedVariantID = lockedID
        return preview
    }

    func isConfirmed(by bundle: TimeBakeBundle?) -> Bool {
        acknowledged && bundle?.lockRequestID == requestID && bundle?.lockedVariantID == lockedID
    }
}

struct TimeBakeBatchProgress: Codable, Equatable, Sendable {
    let variantID: String
    let index: Int
    let count: Int
    var percent = 0

    var fraction: Double {
        (Double(index) + Double(percent) / 100) / Double(max(count, 1))
    }
}

/// 一张壁纸的完整多变体烘焙包。
struct TimeBakeBundle: Codable, Hashable, Sendable {
    var mode: TimeBakeMode
    var preset: TimeBakePreset?
    var isTimeDependent: Bool
    /// 纯静态但随时间切图的壁纸：每个变体仅维护独立抽帧 JPEG，不产 MP4。
    var isStaticPosterOnly: Bool
    var probedAt: Date?
    var probeSignals: [String]
    var maxPairwiseMAE: Double?
    var variants: [TimeBakeVariant]
    /// 当前调度器激活展示的变体 ID。
    var activeVariantID: String?
    /// 用户手动锁定的变体 ID（非空时跳过自动时段切换）。
    var lockedVariantID: String?
    /// 点选与快照的对应标识。旧记录不含此字段，自动解锁也有独立标识。
    var lockRequestID: UUID?

    init(
        mode: TimeBakeMode = .auto,
        preset: TimeBakePreset? = nil,
        isTimeDependent: Bool = false,
        isStaticPosterOnly: Bool = false,
        probedAt: Date? = nil,
        probeSignals: [String] = [],
        maxPairwiseMAE: Double? = nil,
        variants: [TimeBakeVariant] = [],
        activeVariantID: String? = nil,
        lockedVariantID: String? = nil
    ) {
        self.mode = mode
        self.preset = preset
        self.isTimeDependent = isTimeDependent
        self.isStaticPosterOnly = isStaticPosterOnly
        self.probedAt = probedAt
        self.probeSignals = probeSignals
        self.maxPairwiseMAE = maxPairwiseMAE
        self.variants = variants
        self.activeVariantID = activeVariantID
        self.lockedVariantID = lockedVariantID
    }

    /// 是否处于多变体启用且有效状态。
    var isEnabledAndActive: Bool {
        mode != .disabled && isTimeDependent && variants.count > 1
    }

    /// 旧自动包用作息窗口的中点代替探测时刻。只修正旧默认值，保留自定义档位和分组。
    func rebakePlan(at date: Date) -> [TimeBakeVariantSpec] {
        guard isEnabledAndActive else { return [] }
        let target = targetVariant(at: date)?.id
        let upcoming = nextUpcomingVariant(after: date)?.id
        func rank(_ v: TimeBakeVariant) -> Int { v.id == target ? 0 : (v.id == upcoming ? 1 : 2) }
        return variants.sorted { rank($0) < rank($1) }.map { variant in
            var spec = variant.spec
            guard mode == .auto, probedAt != nil else { return spec }
            switch (spec.variantID, spec.sampleMinuteOfDay) {
            case ("night", 1380): spec.sampleMinuteOfDay = 180
            case ("dawn", 390), ("twilight", 390): spec.sampleMinuteOfDay = 420
            case ("dusk", 1050), ("twilight", 1050): spec.sampleMinuteOfDay = 1080
            default: break
            }
            return spec
        }
    }

    /// 构造预设分档变体包（保留已存在的同 ID 变体产物，绝不丢失已有烘焙）。
    static func fromPreset(
        _ preset: TimeBakePreset,
        mode: TimeBakeMode = .custom,
        isStaticPosterOnly: Bool = false,
        preserving existing: TimeBakeBundle? = nil
    ) -> TimeBakeBundle {
        let existingByID = Dictionary(uniqueKeysWithValues: (existing?.variants ?? []).map { ($0.id, $0) })
        let variants = preset.makeInitialVariants().map { base -> TimeBakeVariant in
            if let old = existingByID[base.id] {
                var merged = base
                merged.artifact = old.artifact
                merged.posterPath = old.posterPath
                merged.state = old.state
                merged.updatedAt = old.updatedAt
                return merged
            }
            return base
        }
        return TimeBakeBundle(
            mode: mode,
            preset: preset,
            isTimeDependent: true,
            isStaticPosterOnly: isStaticPosterOnly,
            probedAt: existing?.probedAt ?? .now,
            probeSignals: existing?.probeSignals ?? [],
            maxPairwiseMAE: existing?.maxPairwiseMAE,
            variants: variants,
            activeVariantID: existing?.activeVariantID,
            lockedVariantID: existing?.lockedVariantID.flatMap { id in variants.contains(where: { $0.id == id }) ? id : nil }
        )
    }

    /// 根据渲染器 `probe-time` 聚类结果构造自适应多变体包。
    /// 常见 4 锚点（03:00/07:00/12:00/18:00）会自动映射为语义化时段：
    /// - 1 簇 → 非视觉时间变体（不拆多烘焙）
    /// - 2 簇 → 合并为 2 变体（如白天/夜晚）
    /// - 3 簇 → 如晨昏同色自动合并为 `twilight` 双区间 + 白天 + 夜晚
    /// - 4 簇 → 标准晨/昼/昏/夜 4 变体
    static func fromProbeReport(
        _ report: TimeBakeProbeReport,
        isStaticPosterOnly: Bool = false,
        preserving existing: TimeBakeBundle? = nil
    ) -> TimeBakeBundle {
        guard report.timeDependent, report.clusters.count > 1, !report.samples.isEmpty else {
            return TimeBakeBundle(
                mode: existing?.mode == .disabled ? .disabled : .auto,
                preset: nil,
                isTimeDependent: false,
                isStaticPosterOnly: isStaticPosterOnly,
                probedAt: .now,
                probeSignals: report.staticSignals,
                maxPairwiseMAE: report.maxPairwiseMAE,
                variants: [],
                activeVariantID: nil,
                lockedVariantID: nil
            )
        }

        // 先为每个锚点分配标准时间窗（4 锚点 03/07/12/18 用直观语义窗；其它锚点按圆周中点切分）
        let anchorSlots = buildAnchorSlots(for: report.samples)
        let existingByID = Dictionary(uniqueKeysWithValues: (existing?.variants ?? []).map { ($0.id, $0) })

        var variants: [TimeBakeVariant] = []
        var usedIDs = Set<String>()

        for (clusterIdx, members) in report.clusters.enumerated() {
            let validMembers = members.filter { $0 >= 0 && $0 < anchorSlots.count }
            guard !validMembers.isEmpty else { continue }
            let memberSlots = validMembers.map { anchorSlots[$0] }
            let mergedRanges = mergeAdjacentRanges(memberSlots.map(\.range))

            let (candidateID, labelKey, sampleMinute) = semanticIdentity(
                for: memberSlots,
                clusterIndex: clusterIdx,
                totalClusters: report.clusters.count
            )
            let finalID = usedIDs.insert(candidateID).inserted ? candidateID : "\(candidateID)_\(clusterIdx)"

            var variant = TimeBakeVariant(
                id: finalID,
                labelKey: labelKey,
                ranges: mergedRanges,
                sampleMinuteOfDay: sampleMinute
            )
            if let old = existingByID[finalID] {
                variant.artifact = old.artifact
                variant.posterPath = old.posterPath
                variant.state = old.state
                variant.updatedAt = old.updatedAt
            }
            variants.append(variant)
        }

        let matchedPreset: TimeBakePreset? = {
            if variants.count == 2 { return .dayNight2 }
            if variants.count == 4 { return .fourPhase }
            return nil
        }()

        return TimeBakeBundle(
            mode: existing?.mode == .disabled ? .disabled : .auto,
            preset: matchedPreset,
            isTimeDependent: variants.count > 1,
            isStaticPosterOnly: isStaticPosterOnly,
            probedAt: .now,
            probeSignals: report.staticSignals,
            maxPairwiseMAE: report.maxPairwiseMAE,
            variants: variants,
            activeVariantID: existing?.activeVariantID.flatMap { id in variants.contains(where: { $0.id == id }) ? id : nil },
            lockedVariantID: existing?.lockedVariantID.flatMap { id in variants.contains(where: { $0.id == id }) ? id : nil }
        )
    }

    /// 理想目标变体（优先用户锁定，否则按当前时间匹配）。
    func targetVariant(at date: Date = .now, calendar: Calendar = .current) -> TimeBakeVariant? {
        guard !variants.isEmpty else { return nil }
        if let lockedVariantID,
           let locked = variants.first(where: { $0.id == lockedVariantID }) {
            return locked
        }
        let minute = TimeBakeClockFormatter.minuteOfDay(from: date, calendar: calendar)
        if let hit = variants.first(where: { $0.contains(minuteOfDay: minute) }) {
            return hit
        }
        // 兜底：若存在微小区间空隙，取圆周距离最近的变体
        return variants.min { $0.circularDistanceMinutes(from: minute) < $1.circularDistanceMinutes(from: minute) }
    }

    /// 可立即播放/展示的变体：目标已就绪则直接返回；未就绪时自动回退到时间距离最近的已就绪变体。
    func resolvedPlayableVariant(
        at date: Date = .now,
        calendar: Calendar = .current,
        isPlayable: (TimeBakeVariant) -> Bool
    ) -> TimeBakeVariant? {
        guard !variants.isEmpty else { return nil }
        if let target = targetVariant(at: date, calendar: calendar), isPlayable(target) {
            return target
        }
        let minute = TimeBakeClockFormatter.minuteOfDay(from: date, calendar: calendar)
        let playable = variants.filter(isPlayable)
        return playable.min { lhs, rhs in
            let dl = lhs.circularDistanceMinutes(from: minute)
            let dr = rhs.circularDistanceMinutes(from: minute)
            if dl != dr { return dl < dr }
            return lhs.id < rhs.id
        }
    }

    /// 下一个即将进入的时段变体（供 P1 临近预热使用）。
    func nextUpcomingVariant(after date: Date = .now, calendar: Calendar = .current) -> TimeBakeVariant? {
        guard lockedVariantID == nil,
              let boundary = nextBoundaryDate(after: date, calendar: calendar) else {
            return nil
        }
        return targetVariant(at: boundary.addingTimeInterval(60), calendar: calendar)
    }

    /// 计算严格晚于 `date` 的最早时段切换边界时间点（精准支持跨午夜，供单次定时器使用）。
    func nextBoundaryDate(after date: Date = .now, calendar: Calendar = .current) -> Date? {
        guard isEnabledAndActive, lockedVariantID == nil else { return nil }
        var boundaryMinutes = Set<Int>()
        for variant in variants {
            for range in variant.ranges where range.startMinute != range.endMinute {
                boundaryMinutes.insert(range.startMinute)
                boundaryMinutes.insert(range.endMinute)
            }
        }
        guard !boundaryMinutes.isEmpty else { return nil }

        let startOfToday = calendar.startOfDay(for: date)
        var candidates: [Date] = []
        for minute in boundaryMinutes {
            if let todayBoundary = calendar.date(byAdding: .minute, value: minute, to: startOfToday),
               todayBoundary > date {
                candidates.append(todayBoundary)
            }
            if let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: startOfToday),
               let tomorrowBoundary = calendar.date(byAdding: .minute, value: minute, to: tomorrowStart),
               tomorrowBoundary > date {
                candidates.append(tomorrowBoundary)
            }
        }
        return candidates.min()
    }

    /// 按变体 ID 查询。
    func variant(id: String) -> TimeBakeVariant? {
        variants.first { $0.id == id }
    }

    /// 返回该变体包下所有有效的烘焙视频标准化路径（供零覆盖清理与迁移保护使用）。
    var allArtifactPaths: Set<String> {
        Set(variants.compactMap { variant in
            guard let path = variant.artifact?.videoPath, !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path).standardizedFileURL.path
        })
    }

    var allArtifactURLs: Set<URL> {
        Set(allArtifactPaths.map { URL(fileURLWithPath: $0) })
    }

    var allPosterPaths: Set<String> {
        Set(variants.compactMap { variant in
            guard let path = variant.posterPath, !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path).standardizedFileURL.path
        })
    }

    var readyVariantCount: Int {
        variants.filter { $0.state == .ready }.count
    }

    // MARK: - 聚类辅助

    private struct AnchorSlot {
        let semanticID: String
        let labelKey: String
        let sampleMinute: Int
        let range: TimeMinuteRange
    }

    private static func buildAnchorSlots(for samples: [TimeBakeProbeReport.Sample]) -> [AnchorSlot] {
        // 识别标准 4 锚点（03:00 / 07:00 / 12:00 / 18:00），分配最符合日常作息的语义区间
        if samples.count == 4,
           samples[0].minuteOfDay == 180,
           samples[1].minuteOfDay == 420,
           samples[2].minuteOfDay == 720,
           samples[3].minuteOfDay == 1080 {
            return [
                AnchorSlot(semanticID: "night", labelKey: "timeBake.slot.night", sampleMinute: samples[0].minuteOfDay, range: TimeMinuteRange(startMinute: 19 * 60, endMinute: 5 * 60)),
                AnchorSlot(semanticID: "dawn", labelKey: "timeBake.slot.dawn", sampleMinute: samples[1].minuteOfDay, range: TimeMinuteRange(startMinute: 5 * 60, endMinute: 8 * 60)),
                AnchorSlot(semanticID: "day", labelKey: "timeBake.slot.day", sampleMinute: samples[2].minuteOfDay, range: TimeMinuteRange(startMinute: 8 * 60, endMinute: 16 * 60)),
                AnchorSlot(semanticID: "dusk", labelKey: "timeBake.slot.dusk", sampleMinute: samples[3].minuteOfDay, range: TimeMinuteRange(startMinute: 16 * 60, endMinute: 19 * 60))
            ]
        }

        // 通用锚点：按分钟排序，用相邻锚点圆周中点作为切分边界
        let indexed = samples.enumerated().sorted { $0.element.minuteOfDay < $1.element.minuteOfDay }
        var slotsByOriginalIndex = Array<AnchorSlot?>(repeating: nil, count: samples.count)
        let n = indexed.count
        for pos in 0..<n {
            let (origIdx, cur) = indexed[pos]
            let prev = indexed[(pos + n - 1) % n].element
            let next = indexed[(pos + 1) % n].element
            let prevGap = (cur.minuteOfDay - prev.minuteOfDay + 1440) % 1440
            let nextGap = (next.minuteOfDay - cur.minuteOfDay + 1440) % 1440
            let start = TimeMinuteRange.normalizedMinute(cur.minuteOfDay - prevGap / 2)
            let end = TimeMinuteRange.normalizedMinute(cur.minuteOfDay + (nextGap + 1) / 2)
            let (semID, labelKey) = semanticTag(forMinuteOfDay: cur.minuteOfDay, index: origIdx)
            slotsByOriginalIndex[origIdx] = AnchorSlot(
                semanticID: semID,
                labelKey: labelKey,
                sampleMinute: cur.minuteOfDay,
                range: TimeMinuteRange(startMinute: start, endMinute: end)
            )
        }
        return slotsByOriginalIndex.compactMap { $0 }
    }

    private static func semanticTag(forMinuteOfDay minute: Int, index: Int) -> (String, String) {
        let m = TimeMinuteRange.normalizedMinute(minute)
        switch m {
        case (5 * 60)..<(8 * 60): return ("dawn", "timeBake.slot.dawn")
        case (8 * 60)..<(16 * 60): return ("day", "timeBake.slot.day")
        case (16 * 60)..<(19 * 60): return ("dusk", "timeBake.slot.dusk")
        default: return (index == 0 ? "night" : String(format: "slot_%02d", index), "timeBake.slot.night")
        }
    }

    private static func semanticIdentity(
        for slots: [AnchorSlot],
        clusterIndex: Int,
        totalClusters: Int
    ) -> (id: String, labelKey: String, sampleMinute: Int) {
        let ids = Set(slots.map(\.semanticID))
        if ids == ["dawn", "dusk"] {
            return ("twilight", "timeBake.slot.twilight", slots.first?.sampleMinute ?? 17 * 60 + 30)
        }
        if ids.contains("day") && !ids.contains("night") {
            let daySlot = slots.first { $0.semanticID == "day" } ?? slots[0]
            return ("day", "timeBake.slot.day", daySlot.sampleMinute)
        }
        if ids.contains("night") && !ids.contains("day") {
            let nightSlot = slots.first { $0.semanticID == "night" } ?? slots[0]
            return ("night", "timeBake.slot.night", nightSlot.sampleMinute)
        }
        if slots.count == 1 {
            return (slots[0].semanticID, slots[0].labelKey, slots[0].sampleMinute)
        }
        if totalClusters == 2 {
            return clusterIndex == 0
                ? ("phase_a", "timeBake.slot.day", slots[0].sampleMinute)
                : ("phase_b", "timeBake.slot.night", slots[0].sampleMinute)
        }
        return (String(format: "phase_%02d", clusterIndex), "timeBake.slot.custom", slots[0].sampleMinute)
    }

    /// 合并首尾相接的区间（支持跨午夜衔接，如 `16:00–19:00` + `19:00–05:00` → `16:00–05:00`）。
    private static func mergeAdjacentRanges(_ ranges: [TimeMinuteRange]) -> [TimeMinuteRange] {
        var result = ranges
        var changed = true
        while changed && result.count > 1 {
            changed = false
            outer: for i in 0..<result.count {
                for j in 0..<result.count where i != j {
                    if result[i].endMinute == result[j].startMinute {
                        let merged = TimeMinuteRange(
                            startMinute: result[i].startMinute,
                            endMinute: result[j].endMinute
                        )
                        let hi = max(i, j)
                        let lo = min(i, j)
                        result.remove(at: hi)
                        result.remove(at: lo)
                        result.append(merged)
                        changed = true
                        break outer
                    }
                }
            }
        }
        return result.sorted { $0.startMinute < $1.startMinute }
    }
}
