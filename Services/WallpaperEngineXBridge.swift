import Foundation
import AppKit
import Combine
import ImageIO

/// 只控制恢复调度，不改变 Scene 首帧预算或几何身份校验。
/// 连续相同的全屏拓扑采样才可启动；缺屏时等到有界采样结束再恢复仍在线的原目标。
enum WallpaperWakeTopologyPolicy {
    static let maximumSamples = 33
    static let requiredStableSamples = 7 // 250ms 采样，连续稳定至少 1.5s
    static let maximumRecoveryAttempts = 3

    struct Gate {
        private var lastSignature: String?
        private(set) var stableSamples = 0

        mutating func observe(signature: String, valid: Bool) {
            stableSamples = valid ? (lastSignature == signature ? stableSamples + 1 : 1) : 0
            lastSignature = valid ? signature : nil
        }

        var isStable: Bool { stableSamples >= WallpaperWakeTopologyPolicy.requiredStableSamples }

        func canStart(allExpectedPresent: Bool, sample: Int) -> Bool {
            isStable && (allExpectedPresent || sample == WallpaperWakeTopologyPolicy.maximumSamples - 1)
        }
    }

    static func shouldRetry(attempt: Int, requestIsCurrent: Bool, completed: Bool) -> Bool {
        requestIsCurrent && !completed && attempt < maximumRecoveryAttempts
    }

    /// 再次睡眠只中断执行，不代表用户放弃壁纸；主动停止则必须清空意图。
    static func requestsAfterCancellation<Request>(
        _ requests: [UUID: Request], completed: Set<UUID>, preservePending: Bool
    ) -> [UUID: Request] {
        guard preservePending else { return [:] }
        return requests.filter { !completed.contains($0.key) }
    }
}

/// 仅记录本次 Helper 收到成功 set 回执的槽位。恢复记录不是窗口所有权：
/// 断屏后同一 index 可以被别的显示器复用，重新排序也不会搬动 daemon 内的 WebView。
private struct WebWallpaperSlots {
    struct Binding: Equatable {
        let screenID: String
        let fingerprint: String
        let index: Int
        let token = UUID()
        var wasDisconnected = false
    }

    private var bindings: [Int: Binding] = [:]

    func binding(for screenID: String) -> Binding? {
        bindings.values.first { $0.screenID == screenID }
    }

    /// set 会先拆除旧窗口。发出前就撤销旧归属，等待期间不能再向它发 pause/stop。
    mutating func beginSet(at index: Int) -> Binding? {
        bindings.removeValue(forKey: index)
    }

    mutating func installed(_ binding: Binding) {
        bindings[binding.index] = binding
    }

    mutating func release(_ binding: Binding) -> Bool {
        guard bindings[binding.index] == binding else { return false }
        bindings.removeValue(forKey: binding.index)
        return true
    }

    /// daemon 在屏数缩减通知中立即释放越界槽，即使下一条通知又恢复了双屏。
    mutating func trim(to count: Int, onlineIDs: Set<String>) {
        bindings = bindings.filter { $0.key < count }
        // 编号仍有效的窗口可继续停在旧的暂停状态。保留清理权，但重连后必须重新 set。
        for (index, owner) in bindings where !onlineIDs.contains(owner.screenID) {
            bindings[index]?.wasDisconnected = true
        }
    }

    func needsRebind(screenID: String, index: Int, fingerprint: String) -> Bool {
        guard let owner = bindings[index], !owner.wasDisconnected else { return true }
        return owner.screenID != screenID || !WallpaperScreenIdentity.fingerprintsMatch(owner.fingerprint, fingerprint)
    }
}

private let legacyCLIWebCapturePath = "/tmp/wallpaperengine-cli-capture.png"

/// CLI daemon 的 per-screen 截图路径（与 wallpaperengine-cli.swift 中 primaryCapturePath(for:) 保持一致）
private func legacyCLICapturePath(for screen: Int) -> String {
    return "/tmp/wallpaperengine-cli-capture-s\(screen).png"
}

/// 只取当前工程内的预览首帧。不要进入 item 级高清封面缓存或锁屏源。
private enum WebDesktopPreview {
    static func jpeg(in root: URL, candidate: URL?) -> Data? {
        guard root.isFileURL, let candidate, candidate.isFileURL else { return nil }
        let directory = root.resolvingSymlinksInPath().standardizedFileURL
        let file = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard file.path.hasPrefix(directory.path + "/"),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1280
              ] as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(output, image, nil)
        return CGImageDestinationFinalize(output) ? data as Data : nil
    }
}

/// Web 实时壁纸预热期间采集的海报候选。
///
/// 分数只用于避开全黑、过曝开场和低信息量转场帧；它不影响实时渲染本身。
private struct WebPosterCaptureCandidate: Sendable {
    let url: URL
    let score: Double
    let meanLuma: Double
    let lumaVariance: Double
}

/// 与 wallpaperengine-cli daemon IPC 的音频控制消息
private struct WebDaemonAudioMessage: Codable {
    let command: String
    let muted: Bool?
    let volume: Double?
    let screen: Int?
}

/// Web daemon 通用控制消息（goOpaque 等无额外参数的命令）。
private struct WebDaemonControlMessage: Codable {
    let command: String
    let screen: Int?
}

/// Web daemon 沉浸模式控制消息。
private struct WebDaemonImmersionMessage: Codable {
    let command: String
    let enabled: Bool
    let screen: Int?
    let expectsResponse: Bool
}

/// 与 wallpaperengine-cli daemon IPC 的音频频谱数据消息。
/// 协议：command="audioData", spectrum=[128 floats]（0..63=L, 64..127=R）；daemon 不回响应。
private struct WebDaemonAudioDataMessage: Codable {
    let command: String
    let spectrum: [Float]
}

/// Web 壁纸裁切参数。crop/viewport 都是原点左上、y 向下的归一化矩形。
private struct WebCropParameters: Codable {
    let crop: [Double]?
    let viewport: [Double]?
    let letterboxColorHex: String?
    /// 每屏单调递增；daemon 用它丢弃乱序的拖拽更新。
    let cropRevision: UInt64
    let cropTiled: Bool
}

/// Host → daemon：Web 壁纸可视区域。
private struct WebDaemonCropMessage: Codable {
    let command: String
    let crop: [Double]?
    let viewport: [Double]?
    let letterboxColorHex: String?
    let cropRevision: UInt64
    let cropTiled: Bool
    let screen: Int
    let expectsResponse: Bool
}

/// Host → daemon：系统 Now Playing 元数据（低频，fire-and-forget）。
private struct WebDaemonMediaUpdateMessage: Codable {
    let command: String
    let enabled: Bool
    let title: String
    let artist: String
    let albumTitle: String
    let state: Int
    let position: Double
    let duration: Double
    let rate: Double
}

/// Host → daemon：封面 data URL。
private struct WebDaemonMediaThumbnailMessage: Codable {
    let command: String
    let thumbnail: String
}

/// Host → daemon：整首歌词就绪 / 清空（Web 只收 JSON，无 token）。
private struct WebDaemonMediaLyricsMessage: Codable {
    let command: String
    let hasLyrics: Bool
    let title: String
    let artist: String
    let songId: String
    let storefront: String
    let source: String
    let lineCount: Int
    let lines: [WebDaemonLyricLine]
}

private struct WebDaemonLyricLine: Codable {
    let start: Double
    let end: Double?
    let text: String
}

/// Host → daemon：当前歌词行（行变化 / 进度）。
private struct WebDaemonMediaLyricsLineMessage: Codable {
    let command: String
    let index: Int
    let text: String
    let nextText: String
    let previousText: String
    let start: Double
    let end: Double?
    let progress: Double
    let elapsedTime: Double
    let hasLine: Bool
}

/// 进程终止事件（线程安全，通过 os_unfair_lock 传递到 @MainActor）
private struct TerminationEvent: @unchecked Sendable {
    let pid: pid_t
    let screenID: String
    let generation: UInt64
    let status: Int32
    let reason: Process.TerminationReason
}

// MARK: - CGS 私有 API 桥接（桌面层级/标签设置）
// macOS 26 已移除 CGSWindowByID，且 `--wallpaper`/`--background` 参数已自带后台壁纸渲染能力，
// 因此不再使用 CGS API。窗口标签（Stationary/CanJoinAllSpaces）由二进制处理。

/// Scene 窗口与裁剪使用不同单位；只在这里进行 points → pixels 转换。
/// `--screen` 的原点和宽高均为 AppKit points，renderer 自行乘 backing scale。
struct SceneRendererScreenGeometry: Equatable {
    let windowFrame: CGRect
    let backingScaleFactor: CGFloat

    var screenArgument: String {
        let x = Int(windowFrame.origin.x.rounded())
        let y = Int(windowFrame.origin.y.rounded())
        let width = Int(windowFrame.width.rounded())
        let height = Int(windowFrame.height.rounded())
        return "\(x),\(y),\(width),\(height),\(backingScaleFactor)"
    }

    /// CropLayoutEngine 使用物理像素，不能复用 CLI 的 point 尺寸。
    var cropPixelSize: CGSize {
        CGSize(width: (windowFrame.width * backingScaleFactor).rounded(),
               height: (windowFrame.height * backingScaleFactor).rounded())
    }
}

/// 单个屏幕的 wallpaper-wgpu 进程信息
private struct ScreenProcessInfo {
    let pid: pid_t
    let process: Process
    let generation: UInt64
    var screenID: String
    let logFile: FileHandle?
    let audioControlURL: URL?
    /// `--crop-control` JSON 文件路径（wgpu 每 200ms 轮询，热更新 self.crop）。
    /// 拖拽 / 提交时 Bridge 重写此文件，进程无需重启即可应用新裁切。
    let cropControlURL: URL?
    /// `--canvas-size-file` JSON 文件路径（wgpu scene 就绪后写出 ortho 尺寸，App 读取做 crop 计算）。
    let canvasSizeURL: URL?
    /// `--wallpaper-control` JSON 文件路径（wgpu 每 200ms 轮询，热切换壁纸/更新属性）。
    /// 首次启动时传入此参数，后续切换壁纸只写此文件，不杀进程。
    let wallpaperControlURL: URL?
    /// `--immersion-control` JSON 文件路径（独立于 handoff 协议，热切换沉浸顶层）。
    let immersionControlURL: URL?
    /// 保留建窗时的 point 原点、尺寸及 backing scale；任一项变化均不能复用旧窗口。
    let launchedScreenGeometry: SceneRendererScreenGeometry
    /// 首帧等待预算基点：fresh launch = 渲染进程 spawn 完成时刻。
    /// Helper 冷启动首次解压内嵌 assets 发生在 spawn 之前（可能 5~8s），
    /// 首帧死线必须从 spawn 之后起算，否则重场景加载会被解压时间挤爆预算。
    let sceneBudgetStartedAt: Date
    /// 交接等待期间即使进程已退出也保留其真实退出原因，避免被误报为控制确认超时。
    var handoffTermination: (reason: String, isError: Bool)?
}

private struct RendererAudioControlState: Codable {
    let muted: Bool
    let paused: Bool
    let volume: Double
}

/// `--crop-control` JSON 体：与 wgpu 端 `CropControlFileState` 对应。
/// crop = nil 等价于全图（移除裁切），viewport = nil/全屏 等价于无 letterbox。
private struct RendererCropControlState: Codable {
    /// 归一化裁切框 [x, y, w, h]，原点左上，y 向下。
    let crop: [Float]?
    /// 屏幕可视框（surface 空间归一化），框外为黑色 letterbox。
    let viewport: [Float]?
    let presentation: Bool
    let tiled: Bool
    let letterbox_color: [Float]
}

/// 负责与 wallpaper-wgpu 渲染器通信的桥接层
///
/// **设计变化（相对于旧 wallpaperengine-cli，已废弃）：**
/// - 旧版：通过 Unix Socket IPC 与 daemon 进程通信，支持 set/stop/pause/resume 命令
/// - 新版：直接管理 wallpaper-wgpu 进程，通过 SIGSTOP/SIGCONT 暂停/恢复，terminate() 停止
///
/// **scene** 均由 wallpaper-wgpu 渲染，与本机视频壁纸一样属于「动态壁纸」：
/// `isControllingExternalEngine` 为真时菜单栏应走 pause/resume/stop 走此桥接层，
/// 而非 `VideoWallpaperManager`。
@MainActor
final class WallpaperEngineXBridge: ObservableObject {
    static let shared = WallpaperEngineXBridge()

    private struct ScreenConfigurationSignature: Equatable {
        let screenID: String
        let originX: Int
        let originY: Int
        let width: Int
        let height: Int
        let scale: Int

        init(screen: NSScreen) {
            let frame = screen.frame
            self.screenID = screen.wallpaperScreenIdentifier
            self.originX = Self.quantize(frame.origin.x)
            self.originY = Self.quantize(frame.origin.y)
            self.width = Self.quantize(frame.width)
            self.height = Self.quantize(frame.height)
            self.scale = Self.quantize(screen.backingScaleFactor)
        }

        private static func quantize(_ value: CGFloat) -> Int {
            Int((value * 1000).rounded())
        }
    }

    // MARK: - Published State

    /// 当前是否由 wallpaper-wgpu 接管桌面壁纸
    @Published private(set) var isControllingExternalEngine = false {
        didSet { if oldValue != isControllingExternalEngine { desktopPresentationChanged() } }
    }
    @Published private(set) var isExternalPaused = false
    /// 每次每屏渲染状态变化时递增，供依赖具体壁纸路径的 UI 刷新。
    @Published private(set) var renderStateChangeCount: UInt64 = 0
    /// 沉浸模式激活标志：热切换在线 Scene/Web 窗口层级，并在冷启新进程时继承。
    private var isImmersionModeActive = false

    // MARK: - 进程管理

    /// 每个屏幕的 wallpaper-wgpu 进程信息（key = screenID）
    private var screenProcesses: [String: ScreenProcessInfo] = [:] {
        didSet { if oldValue.keys != screenProcesses.keys { desktopPresentationChanged() } }
    }

    private func desktopPresentationChanged() {
        guard BackgroundRuntimeRole.isHelper, !BackgroundRuntimeRole.isIsolatedTest else { return }
        LockScreenWallpaperService.shared.scheduleDesktopOwnershipUpdate()
    }
    /// 渲染器运行期健康巡检循环（alpha 卡死 / 外部 SIGSTOP / 残留 overlay 遮挡）。
    private var rendererHealthLoop: Task<Void, Never>?
    /// 巡检日志节流（key = 事件:screenID，60s 内同类只记一次）。
    private var rendererHealthLogAt: [String: Date] = [:]
    /// 从系统进程表发现的桌面 Scene renderer。它们可能来自上一次崩溃的
    /// WaifuX，已经不在 `screenProcesses` 中，但窗口仍能重新抢占桌面层。
    private struct DiscoveredDesktopRenderer {
        let pid: pid_t
        let parentPID: pid_t
        let command: String
    }
    private enum RenderKind: String, Codable {
        case scene
        case web
    }
    private struct ScreenRenderState: Codable {
        let screenID: String
        let screenFingerprint: String
        let path: String
        let renderKind: RenderKind
        let userProperties: String?
        /// 历史索引仅供兼容旧版恢复记录，不能作为 stop-screen 的依据。
        let cliScreenIndex: Int?

        init(
            screenID: String,
            screenFingerprint: String,
            path: String,
            renderKind: RenderKind,
            userProperties: String?,
            cliScreenIndex: Int? = nil
        ) {
            self.screenID = screenID
            self.screenFingerprint = screenFingerprint
            self.path = path
            self.renderKind = renderKind
            self.userProperties = userProperties
            self.cliScreenIndex = cliScreenIndex
        }

        private enum CodingKeys: String, CodingKey {
            case screenID, screenFingerprint, path, renderKind, userProperties, cliScreenIndex
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            screenID = try container.decode(String.self, forKey: .screenID)
            screenFingerprint = try container.decode(String.self, forKey: .screenFingerprint)
            path = try container.decode(String.self, forKey: .path)
            renderKind = try container.decode(RenderKind.self, forKey: .renderKind)
            userProperties = try container.decodeIfPresent(String.self, forKey: .userProperties)
            cliScreenIndex = try container.decodeIfPresent(Int.self, forKey: .cliScreenIndex)
        }
    }

    /// Keep the current renderer visible while a replacement warms up behind it.
    private struct PreservedRenderer {
        let info: ScreenProcessInfo
        let state: ScreenRenderState?
    }
    private var activeRenderKind: RenderKind? {
        didSet { if oldValue != activeRenderKind { desktopPresentationChanged() } }
    }
    private var screenRenderStates: [String: ScreenRenderState] = [:] {
        didSet {
            renderStateChangeCount &+= 1
            desktopPresentationChanged()
        }
    }
    /// 每个进程的终止 watchdog（key = pid）
    private var screenWatchdogs: [pid_t: DispatchWorkItem] = [:]
    /// crop 等待 Task（key = screenID），新的 setWallpaper 开始前先 cancel 旧的
    private var cropWaitTasks: [String: Task<Void, Never>] = [:]
    /// Scene 路径 → orthogonalprojection 尺寸；nil 表示读过但没有。
    private var sceneCanvasSizeCache: [String: CGSize?] = [:]
    /// 每屏最近一次读到的 scene canvas 尺寸。热切换会删 canvas-size 文件，新文件没写出前用它重算 crop。
    private var lastCanvasSizeByScreenID: [String: CGSize] = [:]
    /// Web crop 必须按 revision 顺序发送，避免并发 socket 让 daemon 丢掉最新位置。
    private let webCropSendQueue = DispatchQueue(
        label: "com.waifux.wallpaper.web-crop-ipc",
        qos: .userInitiated
    )
    /// 非隔离存储所有活跃 PID，供 deinit 中安全清理
    private nonisolated(unsafe) var _deinitPIDs: Set<pid_t> = []
    /// 启动批次号，防止旧进程的 terminationHandler 污染新进程状态
    private var launchGeneration: UInt64 = 0
    /// 烘焙静态资源同步代次：新的 setWallpaper 会递增，旧后台任务自动作废
    private var bakedStaticUpdateGeneration: UInt64 = 0
    /// 预览和高清图分开轮换，各工程之间不干扰。
    private var desktopSlots: [String: Int] = [:]
    /// Web 海报收尾令牌（按屏）。每次 scheduleWebPosterCapture 给目标屏换新令牌；
    /// 旧收尾任务在每个 await 之后核对，令牌变了就既不写桌面也不发 goOpaque，
    /// 防止 A 的海报晚到盖掉 B、或 A 的 goOpaque 打到 B 的新窗口上。
    /// 不用全局 wallpaperSwitchGeneration：多屏时另一块屏换壁纸会误杀本屏收尾。
    private var webPosterFinalizeTokens: [String: UUID] = [:]
    /// The owner acquired by setWallpaper, never a fresh token acquired by a late poster/bake task.
    private var webCrossTypeRequests: [String: WallpaperCrossTypeTransitionCoordinator.RequestToken] = [:]
    private var webSlots = WebWallpaperSlots()
    private var pendingWebCommands: [Int: (id: UUID, task: Task<Void, Never>)] = [:]
    /// 海报写进系统桌面后，Web 窗口保持半透明多久再转不透明。
    /// 菜单栏 backdrop 懒采样约 10s 一次，转不透明会挂起壁纸层；
    /// 此前写完 1s 就转，采样节拍没到 → 菜单栏停在上一张。留出 1.5 个采样周期。
    private static let webOpaqueHoldAfterDesktopWrite: UInt64 = 15_000_000_000

    // MARK: - 线程安全的进程终止事件管道

    /// terminationHandler 在后台线程执行，不能用任何闭包方式传递到 @MainActor（Swift 6 断言拦截）。
    /// 改用 os_unfair_lock 指针保护的标志位，由 @MainActor 方法择机消费。
    private nonisolated(unsafe) let terminationLockPtr: UnsafeMutablePointer<os_unfair_lock> = {
        let ptr = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        ptr.initialize(to: os_unfair_lock())
        return ptr
    }()
    private nonisolated(unsafe) var pendingTerminations: [pid_t: TerminationEvent] = [:]
    private nonisolated(unsafe) var terminationPendingFlag = false

    // MARK: - 防重复启动锁

    /// 正在设置壁纸中（防止 `restoreIfNeeded` 等场景重复调用 `setWallpaper`）
    private(set) var isSettingWallpaper = false
    private var isTerminating = false
    private var legacyClientProcesses: [Int32: OwnedProcessIdentity] = [:]
    /// 跨类型切换代次：新的 apply/static/video 请求会递增，旧 setWallpaper 收尾直接退出。
    private var wallpaperSwitchGeneration: UInt64 = 0
    /// 视频 -> Scene/Web 的准备态。旧视频由 VideoWallpaperManager 保持到这里
    /// 完成；状态按屏幕记录，避免多屏中一块屏超时影响其它屏。
    private struct PendingCrossTypeTransition {
        let generation: UInt64
        let path: String
        let renderKind: RenderKind
        let screenIDs: Set<String>
        let startedAt: Date
    }
    private var pendingCrossTypeTransition: PendingCrossTypeTransition?

    // MARK: Scene 安全交接（静态先行）

    /// 每个渲染进程的交接 session：session ID 只对启动时传入的那个 pid 有效。
    fileprivate struct SceneHandoffSession {
        let pid: pid_t
        let sessionID: String
        let statusURL: URL
        var nextSeq: UInt64
    }
    fileprivate var sceneHandoffSessions: [String: SceneHandoffSession] = [:]
    private var activeDesktopSamples: [String: pid_t] = [:]
    private var nextDesktopSample: UInt64 = 0
    private var presentedSceneOwners: [String: WallpaperCrossTypeTransitionCoordinator.RequestToken] = [:]
    /// 每屏请求所有权：同屏最新请求胜出，不相交屏互不取消。
    fileprivate var sceneOwnership = SceneScreenOwnershipTable()
    /// 正在进行 Scene 交接的屏（判断新请求与旧请求是否相交）。
    fileprivate var sceneHandoffInFlightScreenIDs: Set<String> = []

    // MARK: - 持久化状态

    private var lastWallpaperPath: String?
    private var targetScreenIDs = Set<String>()
    private var targetScreenFingerprints = Set<String>()
    private var cancellables = Set<AnyCancellable>()
    /// 每个 daemon 屏幕索引的最新 Web crop 版本；用于抵御并发 socket 到达乱序。
    private var webCropRevisionByScreenIndex: [Int: UInt64] = [:]

    /// WE Web 壁纸音频中继当前是否对应于活跃壁纸（基于 project.json audio 标志）
    private var audioRelayActiveForCurrentWallpaper = false
    /// 暂停前的 relay 状态，恢复时还原
    private var wasAudioRelayActiveBeforePause = false
    /// WE Web 壁纸 Media Integration 中继是否活跃（任意 web 壁纸）
    private var mediaRelayActiveForCurrentWallpaper = false
    /// 暂停前 media relay 是否活跃
    private var wasMediaRelayActiveBeforePause = false

    private let lastWallpaperPathKey = "we_last_wallpaper_path_v1"
    private let controllingExternalKey = "we_controlling_external_v1"
    private let targetScreenIDsKey = "we_target_screen_ids_v1"
    private let targetScreenFingerprintsKey = "we_target_screen_fingerprints_v1"
    private let screenRenderStatesKey = "we_screen_render_states_v2"

    // MARK: - 屏幕变化观察

    /// 屏幕参数变化（分辨率、显示器热插拔等）时重启渲染进程
    private var screenChangeRestartWorkItem: DispatchWorkItem?
    private var pendingWebScreenChange = false
    private var screenChangeGeneration: UInt64 = 0
    private var lastAppliedScreenConfigurations: [ScreenConfigurationSignature] = []
    /// 通知风暴去抖：同签名 15s 内只打一次 ERROR 日志。
    private var lastScreenChangeLogSignature: String?
    private var lastScreenChangeLogSignatureAt = Date.distantPast
    /// 合盖唤醒后的 renderer 重建任务。scene 的 Metal surface 与 Web 的 WKWebView
    /// 都可能在深度睡眠后保持进程存活却不再出帧，不能只依赖 AutoPause 的 resume。
    private var wakeRecoveryTask: Task<Void, Never>?
    private var wakeRecoveryGeneration: UInt64 = 0
    private struct WakeRecoveryRequest {
        let id: UUID
        let state: ScreenRenderState
    }
    /// 原始恢复意图不依赖失败后可能被清掉的运行态；用户同屏新请求会移除此令牌。
    private var wakeRecoveryRequests: [UUID: WakeRecoveryRequest] = [:]
    private var completedWakeRecoveryRequests: Set<UUID> = []
    private var sleepScreenFingerprints: Set<String> = []
    /// 仅记录息屏时仍在播放的屏幕，唤醒后不能恢复用户原本手动暂停的屏幕。
    private var displaySleepPausedScreenIDs: Set<String> = []
    private var isDisplayAsleep = false

    // MARK: - Scene 渲染器自愈

    /// 渲染器终止意图。切换壁纸、退出、断屏、暂停这些主动路径，以及内存看门狗的
    /// 自毁，都不该被当成"意外死亡"去重建；只有崩溃、被外部 kill、Metal surface
    /// 死亡这类事件才进自愈队列。
    private enum RendererTerminationIntent {
        case userInitiated
        case memoryWatchdog
    }

    /// 已主动发出 SIGTERM 的渲染进程，`terminationHandler` 消费事件时据此判定。
    private var intentionallyTerminatedPIDs: Set<pid_t> = []
    /// 被内存看门狗判定超限而终止的渲染进程，用于把这次自毁按错误级别留痕。
    private var watchdogTerminatedPIDs: Set<pid_t> = []

    /// 一次待自愈的 scene 屏记录。
    private struct PendingSceneRecovery {
        var path: String
        var userProperties: String?
        var attempts: Int
        var windowStart: Date
        var nextAttemptAt: Date
    }

    /// 意外退出的 scene 渲染器（key = screenID）。由 10s 健康巡检按退避重建。
    private var pendingSceneRecoveries: [String: PendingSceneRecovery] = [:]
    /// 正在执行的重建任务。`setWallpaper` 会被 `wallpaperSwitchGeneration` 顶掉，
    /// 多屏并发重建会互相取消，因此所有重建串行排队在这一个 Task 里。
    private var sceneRecoveryTask: Task<Void, Never>?
    /// 退避序列 30s → 120s → 300s；1 小时窗口内最多 3 次，避免坏壁纸被无限重启。
    private let sceneRecoveryBackoff: [TimeInterval] = [30, 120, 300]
    private let sceneRecoveryWindow: TimeInterval = 3600

    // MARK: - 初始化

    private var remoteScreens: [String: [String: Any]] = [:]
    private var remoteIsWeb = false
    private var remoteIsScene = false

    func backgroundSnapshot() -> [String: Any] {
        var screens: [String: Any] = [:]
        for screen in NSScreen.screens where isManaging(screen: screen) {
            var state: [String: Any] = ["paused": isPaused(screenID: screen.wallpaperScreenIdentifier), "web": isWebWallpaperOn(screen: screen), "live": hasLivePresentation(on: screen)]
            state["path"] = currentWallpaperPath(for: screen)
            if let size = canvasSize(for: screen) { state["size"] = [Double(size.width), Double(size.height)] }
            screens[screen.wallpaperScreenIdentifier] = state
        }
        var result: [String: Any] = ["screens": screens, "controlling": isControllingExternalEngine, "paused": isExternalPaused, "web": isCurrentWallpaperWeb, "scene": isCurrentWallpaperScene, "change": NSNumber(value: renderStateChangeCount)]
        result["path"] = currentWallpaperPathForDesign
        return result
    }

    private func receiveBackgroundSnapshot(_ snapshot: [String: Any]) {
        guard let values = snapshot["engine"] as? [String: Any] else { return }
        remoteScreens = values["screens"] as? [String: [String: Any]] ?? [:]
        lastWallpaperPath = values["path"] as? String
        remoteIsWeb = values["web"] as? Bool ?? false
        remoteIsScene = values["scene"] as? Bool ?? false
        isControllingExternalEngine = values["controlling"] as? Bool ?? false
        isExternalPaused = values["paused"] as? Bool ?? false
        renderStateChangeCount = (values["change"] as? NSNumber)?.uint64Value ?? 0
    }

    private init() {
        if BackgroundRuntimeRole.isRemoteUI {
            BackgroundRuntimeBridge.observe { [weak self] snapshot in self?.receiveBackgroundSnapshot(snapshot) }
            return
        }

        // 监听 VideoWallpaperManager 恢复自己播放时，清空外部接管标记。
        // 显式 @MainActor 标注闭包，不加 Task { @MainActor } 包装（包装本身也会触发断言）
        VideoWallpaperManager.shared.$currentVideoURL
            .receive(on: DispatchQueue.main)
            .sink { @MainActor [weak self] url in
                guard let self = self else { return }
                if url != nil {
                    self.updateControlStateFromScreenStates()
                }
            }
            .store(in: &cancellables)

        // 监听屏幕参数变化（分辨率变更、显示器连接/断开）
        // 用 Combine publisher 替代 addObserver（后者不接受 @MainActor 闭包）
        NotificationCenter.default.publisher(
            for: NSApplication.didChangeScreenParametersNotification
        )
        .receive(on: DispatchQueue.main)
        .sink { @MainActor [weak self] _ in
            guard let self = self else { return }
            self.handleScreenParametersChanged()
        }
        .store(in: &self.cancellables)

        // 监听可视区域 crop 变更（菜单调节 / overlay 拖拽）→ 重启该屏 wallpaper-wgpu 进程
        NotificationCenter.default.publisher(
            for: DisplayCropSettingsStore.cropDidChangeNotification
        )
        .receive(on: DispatchQueue.main)
        .sink { @MainActor [weak self] note in
            guard let self = self else { return }
            self.handleCropDidChange(note)
        }
        .store(in: &self.cancellables)

        // 息屏与系统睡眠是两种事件：前者系统仍可能运行，需主动暂停 WE renderer。
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)
            .receive(on: DispatchQueue.main)
            .sink { @MainActor [weak self] _ in
                self?.handleDisplaySleep()
            }
            .store(in: &self.cancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: DispatchQueue.main)
            .sink { @MainActor [weak self] _ in
                self?.handleDisplaySleep()
            }
            .store(in: &self.cancellables)

        // 合盖后的系统唤醒有时只发 didWake，有时还会补发 screensDidWake。
        // 两者统一防抖到一次 renderer 重建，避免 scene Metal / WebView 保留失效表面而黑屏。
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { @MainActor [weak self] _ in
                self?.isDisplayAsleep = false
                self?.scheduleWakeRecovery(reason: "systemWake")
            }
            .store(in: &self.cancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { @MainActor [weak self] _ in
                self?.isDisplayAsleep = false
                self?.scheduleWakeRecovery(reason: "screensWake")
            }
            .store(in: &self.cancellables)

        // Space 切换：macOS 27 新 WindowManager 下 wallpaper-wgpu / wallpaperengine-cli 窗口的
        // Stationary/CanJoinAllSpaces 标签可能失效，切到其它 Space 后动态层
        // 留在原 Space（渲染正常但桌面看不到）。立即 + 动画落定后二次拉回当前 Space。
        NSWorkspace.shared.notificationCenter.publisher(
            for: NSWorkspace.activeSpaceDidChangeNotification
        )
        .receive(on: DispatchQueue.main)
        .sink { @MainActor [weak self] _ in
            guard let self else { return }
            self.reassertRendererWindowsOnCurrentSpace()
            self.pendingSpaceReassertWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                self?.reassertRendererWindowsOnCurrentSpace()
            }
            self.pendingSpaceReassertWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: workItem)
        }
        .store(in: &self.cancellables)

        // Web 烘焙完成后，若该工程正作为实时 Web 壁纸运行，立刻将新 MP4 同步给锁屏。
        // 不能等首次静帧兜底的 6 秒定时器，否则会出现已有 MP4 仍短暂走静态帧的竞态。
        NotificationCenter.default.publisher(for: .sceneOfflineBakeDidComplete)
            .filter { $0.userInfo?["manualVariantRebake"] as? Bool != true }
            .compactMap { $0.object as? SceneBakeArtifact }
            .filter { $0.renderer == .wallpaperEngineWeb }
            .receive(on: DispatchQueue.main)
            .sink { @MainActor [weak self] artifact in
                self?.syncCompletedWebBakeIfActive(artifact)
            }
            .store(in: &self.cancellables)
    }

    deinit {
        for pid in _deinitPIDs {
            if kill(pid, 0) == 0 {
                kill(pid, SIGKILL)
            }
        }
    }

    // MARK: - App 可用性

    var isWallpaperEngineXInstalled: Bool {
        WorkshopService.isWallpaperEngineAppInstalled()
    }

    var isWallpaperEngineXRunning: Bool {
        let bundleId = "com.WallpaperEngineX.app"
        return NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == bundleId }
    }

    var currentWallpaperPathForDesign: String? {
        lastWallpaperPath ?? screenRenderStates.values.first?.path
    }

    /// 返回指定屏幕上正在渲染的壁纸文件路径（scene/web）
    func currentWallpaperPath(for screen: NSScreen) -> String? {
        if BackgroundRuntimeRole.isRemoteUI { return remoteScreens[screen.wallpaperScreenIdentifier]?["path"] as? String }
        return renderState(for: screen)?.path
    }

    func reloadCurrentSceneWallpaperForDesign() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("engine.designReload", [:]); return }

        guard isCurrentWallpaperScene, let path = currentWallpaperPathForDesign else { return }
        Task { @MainActor in
            try? await setWallpaper(path: path)
        }
    }

    var isCurrentWallpaperWeb: Bool {
        if BackgroundRuntimeRole.isRemoteUI { return remoteIsWeb }
        return isControllingExternalEngine && activeRenderKind == .web
    }

    var isCurrentWallpaperScene: Bool {
        if BackgroundRuntimeRole.isRemoteUI { return remoteIsScene }
        return isControllingExternalEngine && activeRenderKind == .scene
    }

    /// 当前由本 Bridge 持有的桌面 renderer；覆盖检测不能把壁纸自身当作外应用。
    /// `_deinitPIDs` 也保留交接期间尚未退出的旧 Scene，不能只查新 screenProcesses。
    /// Web PID 文件须核对 UID、可执行文件和 daemon 参数，避免过期 PID 排除别的应用。
    private var cachedLegacyCLIForAutoPause: (url: URL?, updatedAt: TimeInterval)?

    var autoPauseRendererProcessIDs: Set<pid_t> {
        guard !BackgroundRuntimeRole.isRemoteUI else { return [] }
        var result = Set(screenProcesses.values.filter { $0.process.isRunning }.map(\.pid))
        for pid in _deinitPIDs where !result.contains(pid) {
            guard let cli = Self.resolvedCLIExecutableURL(),
                  let identity = OwnedProcessIdentity.capture(pid, expectedExecutables: [cli]),
                  identity.stillMatches() else { continue }
            result.insert(pid)
        }
        // 没有 web daemon pid 文件时绝不在主线程解析 CLI 路径或读磁盘 receipt。
        let webPIDPath = "/tmp/wallpaperengine-cli.pid"
        if access(webPIDPath, R_OK) == 0 {
            let now = ProcessInfo.processInfo.systemUptime
            let legacyCLI: URL?
            if let cached = cachedLegacyCLIForAutoPause, now - cached.updatedAt < 10.0 {
                legacyCLI = cached.url
            } else {
                let resolved = Self.resolvedLegacyCLIExecutableURL()
                cachedLegacyCLIForAutoPause = (resolved, now)
                legacyCLI = resolved
            }
            if let cli = legacyCLI,
               let identity = OwnedDaemonPIDFile.identity(
                   at: URL(fileURLWithPath: webPIDPath), expectedExecutables: [cli]
               ), identity.stillMatches() {
                result.insert(identity.pid)
            }
        }
        return result
    }

    // MARK: - 复制当前帧（媒体详情「复制静态图片」）

    /// 抓取外部渲染引擎（scene 渲染进程 / web daemon）桌面壁纸窗口的当前画面。
    /// 仅在已授予屏幕录制权限且能找到渲染窗口时返回帧；拿不到返回 nil（调用方回退静态封面）。
    /// 调用方须先确认详情项命中的是外部渲染壁纸，避免与内置视频并存时抓错屏。
    func captureExternalRendererFrameForCopy() -> CGImage? {
        guard isControllingExternalEngine else { return nil }
        guard CGPreflightScreenCaptureAccess() else { return nil }

        var pids: [pid_t] = []
        if activeRenderKind == .scene {
            pids = screenProcesses.values
                .filter { kill($0.pid, 0) == 0 }
                .map(\.pid)
        } else if activeRenderKind == .web, let daemonPID = Self.webDaemonPIDIfRunning {
            pids = [daemonPID]
        }
        guard !pids.isEmpty else { return nil }

        return Self.captureLargestWindowFrame(ownedBy: pids, ownerNames: [])
    }

    /// 抓取 Helper 进程桌面视频窗口的当前画面（内置 AVPlayer 视频壁纸）。
    /// Helper 是后台 agent，可能不在 runningApplications；窗口 ownerName 作兜底匹配。
    func captureHelperVideoWindowFrameForCopy() -> CGImage? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        var pids: [pid_t] = []
        if let helperApp = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.waifux.app.helper"
        }), helperApp.processIdentifier > 0 {
            pids.append(pid_t(helperApp.processIdentifier))
        }
        return Self.captureLargestWindowFrame(ownedBy: pids, ownerNames: ["WaifuXHelper"])
    }

    /// daemon 启动时写 `/tmp/wallpaperengine-cli.pid`（wallpaperengine-cli.swift 写入点），退出清理。
    private static var webDaemonPIDIfRunning: pid_t? {
        guard let text = try? String(contentsOfFile: "/tmp/wallpaperengine-cli.pid", encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0, kill(pid, 0) == 0 else { return nil }
        return pid
    }

    /// 候选进程（pid 命中；pid 集为空时按 ownerName 兜底）中 bounds 面积最大的桌面壁纸窗口，抓当前帧。
    /// `.nominalResolution`：winit/Metal 窗口在 Retina 下用 bestResolution 会得到只填充
    /// 1/4 的画布（同 BakeService.captureWindowFrameWithCoreGraphics 的成熟参数）。
    private static func captureLargestWindowFrame(ownedBy pids: [pid_t], ownerNames: [String]) -> CGImage? {
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let pidSet = Set(pids.map(Int.init))
        var bestWindowID: CGWindowID?
        var bestArea: Double = 0
        for window in list {
            if !pidSet.isEmpty {
                guard let ownerPID = window[kCGWindowOwnerPID as String] as? Int,
                      pidSet.contains(ownerPID) else { continue }
            } else {
                let owner = window[kCGWindowOwnerName as String] as? String ?? ""
                guard ownerNames.contains(owner) else { continue }
            }
            guard let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let width = (bounds["Width"] as? NSNumber)?.doubleValue,
                  let height = (bounds["Height"] as? NSNumber)?.doubleValue else { continue }
            // 排除时钟挂件、托盘等小窗口
            guard width >= 400, height >= 300 else { continue }
            let area = width * height
            if area > bestArea,
               let number = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value {
                bestArea = area
                bestWindowID = number
            }
        }
        guard let windowID = bestWindowID else { return nil }
        return CGWindowListCreateImage(
            .infinite,
            .optionIncludingWindow,
            windowID,
            [.boundsIgnoreFraming, .nominalResolution]
        )
    }

    func prepareForNonExternalWallpaperSwitch(on screens: [NSScreen], reason: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("engine.prepareSwitch", ["screens": screens, "reason": reason]); return }

        invalidateWakeRecovery(on: screens)
        wallpaperSwitchGeneration &+= 1
        bakedStaticUpdateGeneration &+= 1
        if pendingCrossTypeTransition != nil {
            pendingCrossTypeTransition = nil
            AppLogger.debug(.wallpaper, "作废未完成的跨类型交接", metadata: [
                "reason": reason,
                "generation": wallpaperSwitchGeneration
            ])
        }
        let screenIDs = Set(screens.map(\.wallpaperScreenIdentifier))
        let reaped = terminateUntrackedDesktopRenderers(
            targetScreenIDs: screenIDs,
            reason: reason
        )
        if isSettingWallpaper || !reaped.isEmpty {
            AppLogger.error(.wallpaper, "Non-external wallpaper superseded pending renderer", metadata: [
                "reason": reason,
                "generation": wallpaperSwitchGeneration,
                "isSettingWallpaper": isSettingWallpaper,
                "reapedPIDs": reaped.map(String.init).joined(separator: ","),
                "screens": screens.map(\.wallpaperScreenIdentifier).sorted().joined(separator: ",")
            ])
        }
    }

    // MARK: - 设置壁纸

    /// 使用 wallpaper-wgpu 设置动态壁纸
    /// - Parameters:
    ///   - path: 壁纸目录或 scene.pkg 路径
    ///   - assetsPath: assets-pc 资源目录路径（nil 时从内嵌 assets 解压）
    ///   - targetScreens: 目标屏幕列表（nil 表示所有屏幕）
    ///   - userProperties: 用户属性覆盖 JSON（nil 时不传 --user-properties）
    ///   - forceRestart: 强制重启进程（例如屏幕分辨率变化时），默认 false 走热切换
    ///   - preserveExistingRendererUntilReady: 强制重启时保留旧 renderer 到新 renderer
    ///     完成首帧准备，避免桌面出现黑场或缩放闪动
    ///   - requireAllTargetScreens: 全局同步事务必须在每个目标屏成功完成；任一屏失败时交由调用方回滚。
    func setWallpaper(
        path: String,
        assetsPath: String? = nil,
        targetScreens: [NSScreen]? = nil,
        userProperties: String? = nil,
        forceRestart: Bool = false,
        preserveAutoPauseState: Bool = false,
        preserveExistingRendererUntilReady: Bool = false,
        requireAllTargetScreens: Bool = false,
        requestTransitionToken: WallpaperCrossTypeTransitionCoordinator.RequestToken? = nil,
        wakeRecoveryRequestID: UUID? = nil,
        onStageChange: WallpaperApplyStageHandler? = nil
    ) async throws {
        if BackgroundRuntimeRole.isRemoteUI { _ = try await BackgroundRuntimeBridge.request("engine.apply", ["path": path, "assets": assetsPath, "screens": targetScreens, "properties": userProperties, "restart": forceRestart, "preservePause": preserveAutoPauseState, "preserveRenderer": preserveExistingRendererUntilReady, "requireAll": requireAllTargetScreens]); return }
        guard !isTerminating, !Task.isCancelled else { throw CancellationError() }
        if let wakeRecoveryRequestID {
            guard let request = wakeRecoveryRequests[wakeRecoveryRequestID],
                  let screens = targetScreens, screens.count == 1,
                  let live = liveScreenForWakeRecovery(request.state),
                  live.wallpaperScreenFingerprint == screens[0].wallpaperScreenFingerprint,
                  ScreenConfigurationSignature(screen: live) == ScreenConfigurationSignature(screen: screens[0])
            else { throw CancellationError() }
        } else {
            // 在第一个 await 之前撤销同屏恢复；即使用户的新请求尚未落入 render state，
            // 旧恢复也不能在补重试时把它覆盖回去。不相交屏的令牌不受影响。
            invalidateWakeRecovery(on: targetScreens?.isEmpty == false ? targetScreens! : NSScreen.screens)
        }

        // 拆架构占位：x86_64 包不含 wallpaper-wgpu / 内嵌 assets，scene 渲染入口直接短路，
        // 给出明确的用户可读错误，而不是等到 spawn 阶段才报 EBADARCH。
        if !WallpaperEngineAvailability.sceneRenderingSupported {
            AppLogger.error(.wallpaper, "setWallpaper 被拒绝：x86_64 包不包含 scene 渲染器")
            throw WallpaperEngineError.sceneRendererUnavailable
        }
        VideoWallpaperManager.shared.cancelPendingExternalVideoTransition(
            reason: "WallpaperEngineXBridge.setWallpaper"
        )
        print("[WallpaperEngineXBridge] >>> setWallpaper START path=\(path)")
        let lockScreenInfo: String
        if #available(macOS 26.0, *) {
            lockScreenInfo = "isLockScreenEnabled=\(VideoWallpaperManager.shared.isLockScreenEnabled) isLockScreenExtensionActive=\(VideoWallpaperManager.shared.isLockScreenExtensionActive)"
        } else {
            lockScreenInfo = "N/A"
        }
        AppLogger.error(.wallpaper, "setWallpaper 开始", metadata: [
            "path": path,
            "targetScreens": targetScreens == nil ? "nil(全部)" : "\(targetScreens!.count)屏",
            "isControllingExternalEngine": isControllingExternalEngine,
            "screenProcesses": screenProcesses.count,
            "screenRenderStates": screenRenderStates.count,
            "isExternalPaused": isExternalPaused,
            "lockScreen": lockScreenInfo
        ])

        // 记录当前焦点应用，渲染器启动后恢复焦点（避免新进程窗口抢焦点）
        let previousApp = NSWorkspace.shared.frontmostApplication

        // 处理之前堆积的进程终止事件
        processPendingTermination()

        // 不设拒绝型防重入阀门：已有设置任务在跑时，新请求先递增 generation 把
        // 旧任务作废（它会在下一个 generation 检查点 / 80ms 首帧轮询处自动退出并
        // 释放标志），随后仅短暂让位等它收尾。用户连续/双屏快速设置时，最新一次
        // 永远立即生效，绝不因旧任务占用而静默丢弃或报「请稍后重试」。
        if isSettingWallpaper {
            // Scene 交接：同屏最新请求胜出；不相交显示器上的请求只排队，不作废旧请求。
            let requestedIDs = Set((targetScreens?.isEmpty == false ? targetScreens! : NSScreen.screens)
                .map(\.wallpaperScreenIdentifier))
            let disjointFromSceneHandoff = !sceneHandoffInFlightScreenIDs.isEmpty
                && sceneHandoffInFlightScreenIDs.isDisjoint(with: requestedIDs)
            if !disjointFromSceneHandoff {
                wallpaperSwitchGeneration &+= 1
            }
            AppLogger.error(.wallpaper, disjointFromSceneHandoff
                ? "setWallpaper 等待不相交显示器上的 Scene 交接完成"
                : "setWallpaper 顶掉进行中的旧设置任务(最新请求胜出)", metadata: [
                "path": path,
                "newGeneration": String(wallpaperSwitchGeneration)
            ])
            // 冷缓存过渡图烘焙（约 6s）期间没有检查点，相交请求也要等它走到检查点。
            let yieldDeadline = Date().addingTimeInterval(
                disjointFromSceneHandoff ? 45 : (sceneHandoffInFlightScreenIDs.isEmpty ? 2 : 20)
            )
            while isSettingWallpaper && Date() < yieldDeadline {
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            processPendingTermination()
            guard !isSettingWallpaper else {
                AppLogger.error(.wallpaper, "setWallpaper 让位超时: 旧任务未在任何检查点退出", metadata: ["path": path])
                throw WallpaperEngineError.executionFailed("上一项壁纸设置任务尚未结束，请稍后重试")
            }
        }
        guard !isTerminating, !Task.isCancelled else { throw CancellationError() }
        if let wakeRecoveryRequestID, wakeRecoveryRequests[wakeRecoveryRequestID] == nil {
            throw CancellationError()
        }
        isSettingWallpaper = true
        wallpaperSwitchGeneration &+= 1
        let switchGeneration = wallpaperSwitchGeneration
        var ownsSettingFlag = true
        /// 是否走完了正常出口（scene 的「完成」/ web 分支的 return）。仅供 defer 区分
        /// 「被顶掉/早退」与「正常结束」，不影响任何业务分支。
        var didReachCompletion = false
        func releaseSettingFlag() {
            guard ownsSettingFlag else { return }
            ownsSettingFlag = false
            isSettingWallpaper = false
        }
        defer {
            releaseSettingFlag()
            if pendingWebScreenChange, !isSettingWallpaper, !isTerminating {
                pendingWebScreenChange = false
                handleScreenParametersChanged()
            }
            if didReachCompletion, let wakeRecoveryRequestID,
               wakeRecoveryRequests[wakeRecoveryRequestID] != nil {
                completedWakeRecoveryRequests.insert(wakeRecoveryRequestID)
            }
            // 静默出口追踪：本函数有十余处 `guard wallpaperSwitchGeneration ==
            // switchGeneration else { return }`（被更新请求顶掉）以及 Web 分支的
            // 早 return。它们都不打任何日志，用户报「点了没反应」时日志里只剩
            // 一条「setWallpaper 开始」，无法区分是顶掉、Web 早退还是卡住。
            // 这里只在「没有走到完成标记」时补一条痕迹，正常路径零额外输出。
            if !didReachCompletion {
                // 自动暂停在首帧交接期间延后；失败后若仍保有旧 renderer，
                // 也要补算期间发生的电源/覆盖变化（电池单策略没有轮询兜底）。
                if !isTerminating, wallpaperSwitchGeneration == switchGeneration {
                    DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()
                }
                AppLogger.error(.wallpaper, "setWallpaper 未走到完成标记即退出", metadata: [
                    "path": path,
                    "switchGeneration": switchGeneration,
                    "currentGeneration": wallpaperSwitchGeneration,
                    "superseded": wallpaperSwitchGeneration != switchGeneration,
                    "taskCancelled": Task.isCancelled,
                    "settingFlagReleased": !isSettingWallpaper
                ])
            }
            print("[WallpaperEngineXBridge] <<< setWallpaper END")
        }

        // 无效几何守卫：frame 为 0×0 的屏（虚拟显示器连接过渡态）启动 renderer
        // 只会得到 0×0 窗口且永不显示，表现为「进程活着但桌面无变化」。
        let rawEffectiveScreens: [NSScreen]
        if let screens = targetScreens, !screens.isEmpty {
            rawEffectiveScreens = Self.uniqueLiveScreens(preferred: screens)
        } else {
            rawEffectiveScreens = Self.uniqueLiveScreens(preferred: NSScreen.screens)
        }
        let effectiveScreens = rawEffectiveScreens.filter {
            $0.frame.width >= 1 && $0.frame.height >= 1
        }
        if effectiveScreens.count != rawEffectiveScreens.count {
            let rejected = rawEffectiveScreens
                .filter { $0.frame.width < 1 || $0.frame.height < 1 }
                .map(\.wallpaperScreenIdentifier)
            AppLogger.error(.wallpaper, "setWallpaper 跳过无效几何显示器", metadata: [
                "rejected": rejected.sorted().joined(separator: ","),
                "frames": rawEffectiveScreens.map { "\($0.wallpaperScreenIdentifier)=\($0.frame.width)x\($0.frame.height)" }
                    .sorted()
                    .joined(separator: ",")
            ])
        }
        guard !effectiveScreens.isEmpty else {
            throw WallpaperEngineError.executionFailed("没有可用的壁纸目标显示器（全部无效几何）")
        }
        var preservedRenderers: [String: PreservedRenderer] = [:]
        let crossTypeRequest: WallpaperCrossTypeTransitionCoordinator.RequestToken
        if let requestTransitionToken {
            guard effectiveScreens.allSatisfy({
                WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(requestTransitionToken, on: $0)
            }) else {
                throw GlobalWallpaperSyncCoordinator.WallpaperApplySupersededError(
                    screenIDs: Set(effectiveScreens.map(\.wallpaperScreenIdentifier)),
                    requestToken: requestTransitionToken
                )
            }
            crossTypeRequest = requestTransitionToken
        } else {
            crossTypeRequest = WallpaperCrossTypeTransitionCoordinator.shared.beginRequest(on: effectiveScreens)
        }
        func supersededApplyError() -> GlobalWallpaperSyncCoordinator.WallpaperApplySupersededError? {
            guard !Task.isCancelled, !isTerminating,
                  wallpaperSwitchGeneration != switchGeneration
                    || !WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(crossTypeRequest) else { return nil }
            return GlobalWallpaperSyncCoordinator.WallpaperApplySupersededError(
                screenIDs: Set(effectiveScreens.map(\.wallpaperScreenIdentifier)),
                requestToken: crossTypeRequest
            )
        }
        func ensureSetRequestCurrent() throws {
            guard !Task.isCancelled else { throw CancellationError() }
            if let superseded = supersededApplyError() { throw superseded }
        }
        terminateUntrackedDesktopRenderers(
            targetScreenIDs: Set(effectiveScreens.map(\.wallpaperScreenIdentifier)),
            reason: "setWallpaper"
        )
        let preservesStaticOverlayUntilReady = StaticImageWallpaperOverlayManager.shared
            .hasActiveWallpaper(on: effectiveScreens)

        // 设场景/web 壁纸时只清理目标屏的静态图 overlay。单屏自动轮换不能
        // 误删其他显示器在“系统壁纸同步关闭”时维护的独立静态图。
        // 有可见 overlay 时延后到新内容 ready 后的黑场内清理。
        if !preservesStaticOverlayUntilReady {
            if let screens = targetScreens, !screens.isEmpty {
                for screen in screens {
                    StaticImageWallpaperOverlayManager.shared.clearState(for: screen)
                }
            } else {
                StaticImageWallpaperOverlayManager.shared.clearState()
            }
        }

	// 壁纸切换时使设计面板的缓存失效
	WebWallpaperDesignService.shared.invalidateAllCaches()

		let resolvedPath = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: URL(fileURLWithPath: path)).path
		let renderKind: RenderKind = isWebWallpaper(path: resolvedPath) ? .web : .scene

        // 静态图误入渲染通道守卫。本桥只认 Workshop 工程目录（scene / web）；
        // 一张 .heic/.jpg 之类被送到这里，说明上层分流错了（2026-10-25 实证：
        // `.heic` 因白名单缺 heic 掉进 `case .unknown`，走到这里被判成 .scene，
        // wallpaper-wgpu 报 `VFS open failed`，而 App 侧仍打 `setWallpaper 完成`
        // 判成功 → 用户看到「设了没反应」）。这里在**任何持久化写入之前**诚实失败，
        // 让上层把错误显示出来。正常 scene/web 传的是目录，不会命中。
        var isDirectoryLike: ObjCBool = false
        FileManager.default.fileExists(atPath: resolvedPath, isDirectory: &isDirectoryLike)
        let staticImageExt = URL(fileURLWithPath: resolvedPath).pathExtension.lowercased()
        if !isDirectoryLike.boolValue,
           LocalWallpaperApplyService.staticImageClassificationExts.contains(staticImageExt) {
            AppLogger.error(.wallpaper, "静态图被误送进渲染桥，已拒绝（应按静态壁纸路径应用）", metadata: [
                "path": path,
                "resolvedPath": resolvedPath,
                "ext": staticImageExt,
                "wouldBeRenderKind": renderKind.rawValue
            ])
            throw WallpaperEngineError.executionFailed(
                "这是一张静态图片（.\(staticImageExt)），不能交给动态壁纸渲染器处理：\(URL(fileURLWithPath: path).lastPathComponent)"
            )
        }

        // 启动恢复、显示器重连等路径会直接调用本桥，不能只依赖详情页/调度器入口
        // 取消上一张 Scene 的伴生任务，避免旧壁纸继续生成并写回自己的静帧。
        SceneOfflineBakeService.cancelRealtimeCompanionBake(
            reason: "WallpaperEngineXBridge.setWallpaper"
        )

        // ── Scene 安全交接（阶段一+二）：新场景的精确静态图先盖住旧壁纸并通过展示屏障，
        // 之后才释放旧动态资源、准备新运行时。静态图准备/展示失败且有旧内容时直接抛错，
        // 旧动态壁纸原样保留，不启动新运行时。
        var sceneHandoff: SceneHandoffTransaction?
        /// 失败 / 完成路径已显式处理交接收尾；否则 defer 按「被取代」清理。
        var sceneHandoffSettled = false
        defer {
            if let tx = sceneHandoff, !sceneHandoffSettled {
                if didReachCompletion {
                    endSceneHandoff(tx)
                } else {
                    Task { @MainActor [weak self] in await self?.abandonSupersededSceneHandoff(tx) }
                }
            }
        }
        if renderKind == .scene {
            guard let tx = try await beginSceneHandoff(
                resolvedPath: resolvedPath,
                screens: effectiveScreens,
                userProperties: userProperties,
                generation: switchGeneration,
                crossTypeRequest: crossTypeRequest
            ) else {
                if let superseded = supersededApplyError() { throw superseded }
                throw WallpaperEngineError.executionFailed("Scene handoff ended without a committed result")
            }
            sceneHandoff = tx
            try ensureSetRequestCurrent()
            // 过渡图已覆盖：目标屏旧的持久静态层可以直接清掉（不碰其它屏）。
            if preservesStaticOverlayUntilReady {
                for screen in effectiveScreens {
                    StaticImageWallpaperOverlayManager.shared.clearState(for: screen)
                }
            }
        }

        // 视频 -> Web 的交接期间，旧视频必须是唯一可见的桌面层。Scene 路径已由过渡图
        // 覆盖，旧视频在屏障通过后直接释放（低峰值内存：不让旧/新动态内容长期叠加）。
        let preservesNativeVideoUntilReady = sceneHandoff == nil && VideoWallpaperManager.shared
            .hasNativeVideoWallpaper(on: effectiveScreens)
        try ensureSetRequestCurrent()
	
        // 跨类型切换不能先拆视频窗（Web 路径）。Scene 路径不再保留旧内容在前、
        // 也不再用 30s「超时就放开旧窗口」兜底：超时只进入明确失败态。
        let preservesOldWallpaperUntilReady = sceneHandoff == nil
            && (preservesNativeVideoUntilReady || preservesStaticOverlayUntilReady)
        if preservesNativeVideoUntilReady {
            pendingCrossTypeTransition = PendingCrossTypeTransition(
                generation: switchGeneration,
                path: resolvedPath,
                renderKind: renderKind,
                screenIDs: Set(effectiveScreens.map(\.wallpaperScreenIdentifier)),
                startedAt: Date()
            )
        }
        let oldWallpaperPresentationHold: Task<Void, Never>? = preservesOldWallpaperUntilReady
            ? Task { @MainActor in
                let holdDeadline = Date().addingTimeInterval(30)
                while !Task.isCancelled, Date() < holdDeadline {
                    let ownedScreens = effectiveScreens.filter {
                        WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(crossTypeRequest, on: $0)
                    }
                    guard !ownedScreens.isEmpty else { return }
                    VideoWallpaperManager.shared.keepNativeVideoPresentationFront(on: ownedScreens)
                    StaticImageWallpaperOverlayManager.shared.keepPresentationFront(on: ownedScreens)
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                if !Task.isCancelled {
                    AppLogger.error(.wallpaper, "Cross-type presentation hold timed out, releasing old wallpaper front", metadata: [
                        "holdSeconds": 30,
                        "screens": effectiveScreens.map(\.wallpaperScreenIdentifier).joined(separator: ",")
                    ])
                }
            }
            : nil
        defer { oldWallpaperPresentationHold?.cancel() }

        if !preservesNativeVideoUntilReady {
            print("[WallpaperEngineXBridge] step 1: 无旧视频需要保留，清理本机视频层")
            if let screens = targetScreens, !screens.isEmpty {
                for screen in screens {
                    VideoWallpaperManager.shared.stopNativeVideoWallpaperOnly(for: screen)
                }
            } else {
                VideoWallpaperManager.shared.stopNativeVideoWallpaperOnly()
            }
        } else {
            print("[WallpaperEngineXBridge] step 1: 保留旧视频，等待 \(renderKind.rawValue) 首帧就绪")
        }

        // macOS 26+：清空旧的锁屏镜像帧源缓存。
        // wallpaper-wgpu 渲染的壁纸不参与锁屏镜像推帧，但若用户已在设置中启用
        // 动态锁屏，则不应清除其缓存，否则锁屏会退化回静态壁纸。
        // 使用持久化设置 isLockScreenEnabled 而非 isLockScreenMirroringActive。
        if #available(macOS 26.0, *) {
            if !VideoWallpaperManager.shared.isLockScreenEnabled {
                LockScreenWallpaperService.shared.clearMirroringSourceCache()
            }
        }

        // 2. 处理目标屏幕：已有进程 → 控制文件热切换；无进程 → 清理后启动
        if #available(macOS 26.0, *) {
            LockScreenWallpaperService.shared.clearRealtimeSourceIfNeeded(notify: renderKind != .web)
        }
        let effectiveScreenIDs = Set(effectiveScreens.map(\.wallpaperScreenIdentifier))
        // 新壁纸接管目标屏幕后，旧的自动按屏暂停状态不应泄漏到新进程。
        // 仅清 Set 不够：Scene 进程可能仍处于真实的 SIGSTOP(T) 状态，无法读取
        // wallpaper-control 热切换文件，也无法处理稍后的 SIGTERM。切换开始时必须
        // 先 SIGCONT；完成后 AutoPauseManager 会按当前前台状态重新评估。
        for screen in effectiveScreens {
            if let info = screenProcesses[screen.wallpaperScreenIdentifier] {
                kill(info.pid, SIGCONT)
            }
        }
        if !preserveAutoPauseState {
            perScreenPausedScreenIDs.subtract(effectiveScreenIDs)
            // 普通切换清除旧的自动暂停；唤醒恢复必须保留电池/按屏暂停。
            isExternalPaused = false
            updateRendererAudioControls(paused: false)
        }

        let targetWebStates = screenRenderStates.values.filter { state in
            state.renderKind == .web && effectiveScreenIDs.contains(state.screenID)
        }
        let shouldStopWebForTargets = !targetWebStates.isEmpty
            || (screenRenderStates.isEmpty && activeRenderKind == .web)

        // 如果目标屏幕原先有 Web 壁纸，通过 daemon IPC 停掉这些屏幕的 web 壁纸（不影响其它屏幕）
        if renderKind != .web && shouldStopWebForTargets {
            print("[WallpaperEngineXBridge] 目标屏幕原有 Web 壁纸，通过 daemon IPC 逐屏停止")
            for state in targetWebStates {
                await stopWebSlot(for: state.screenID)?.value
                try ensureSetRequestCurrent()
            }
            for state in targetWebStates {
                screenRenderStates.removeValue(forKey: state.screenID)
            }
        }

        // Web is independent of the system wallpaper extension.
        if renderKind == .web {
            let targetScreenIDs = Set(effectiveScreens.map(\.wallpaperScreenIdentifier))
            let sceneScreenIDsToStop = screenProcesses.keys.filter { targetScreenIDs.contains($0) }
            if !sceneScreenIDsToStop.isEmpty {
                print("[WallpaperEngineXBridge] 切换到 Web 壁纸，清理目标屏幕 \(sceneScreenIDsToStop.count) 个 scene 渲染进程")
                for screenID in sceneScreenIDsToStop {
                    await stopScreenProcess(screenID)
                    try ensureSetRequestCurrent()
                }
            }
        }

        if renderKind == .web {
            try await setWebWallpaper(path: resolvedPath, targetScreens: effectiveScreens, isCurrent: {
                self.wallpaperSwitchGeneration == switchGeneration && !self.isTerminating
                    && WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(crossTypeRequest)
            })
            try ensureSetRequestCurrent()
            for screen in effectiveScreens { webCrossTypeRequests[screen.wallpaperScreenIdentifier] = crossTypeRequest }
            recordRenderState(path: resolvedPath, renderKind: renderKind, screens: effectiveScreens, userProperties: userProperties)
            if let daemonPID = Self.activeWebDaemonPID() {
                scheduleWebDaemonWindowVisibilityGuard(pid: daemonPID)
            }
            releaseSceneHandoff(screenIDs: effectiveScreens.map(\.wallpaperScreenIdentifier), reason: "web wallpaper set")
            releaseSettingFlag()
            if preservesOldWallpaperUntilReady {
                do {
                    try await waitForWebPresentationReady(
                        path: resolvedPath, screens: effectiveScreens, crossTypeRequest: crossTypeRequest
                    )
                } catch {
                    guard wallpaperSwitchGeneration == switchGeneration else { return }
                    await discardPreparedRenderer(on: effectiveScreens)
                    pendingCrossTypeTransition = nil
                    throw error
                }
                try ensureSetRequestCurrent()
                oldWallpaperPresentationHold?.cancel()
                await commitPreparedRendererOverNativeVideo(on: effectiveScreens, requestToken: crossTypeRequest)
                pendingCrossTypeTransition = nil
            }
            if !preserveAutoPauseState {
                DynamicWallpaperAutoPauseManager.shared.clearForegroundPauseForWallpaperSwitch()
            } else {
                // 新 WebView 默认播放。恢复按屏暂停（含手动暂停），再让自动策略重新采样。
                updateExternalPausedStateFromPerScreenPauses()
                sendLegacyWebPlaybackCommand("pause", to: effectiveScreenIDs.intersection(perScreenPausedScreenIDs))
            }
            DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()
            ensureAudioRelayMatchesActiveWallpaper(projectRoot: resolvedPath)
            if isImmersionModeActive {
                sendImmersionToWebDaemon(enabled: true, screen: nil)
            }
            pauseForDisplaySleepIfNeeded()
            Task { @MainActor [weak self] in
                do {
                    try await self?.scheduleWebPosterCapture(
                        path: resolvedPath, targetScreens: effectiveScreens, crossTypeRequest: crossTypeRequest
                    )
                } catch {
                    AppLogger.error(.wallpaper, "[WebPoster] 后台同步失败", metadata: ["error": error.localizedDescription])
                }
            }
            didReachCompletion = true
            return
        }
        // 切到非 web 壁纸：根据其它屏剩余 web 壁纸重新评估是否仍需音频中继
        ensureAudioRelayMatchesActiveWallpaper()

        // 3. 解析 assets 路径（如果内嵌 assets 未解压完成，异步等待后台解压）
        let resolvedAssets: String
        if let ap = assetsPath, !ap.isEmpty {
            resolvedAssets = ap
        } else if let embedded = await WallpaperEngineEmbeddedAssets.awaitAssetsReady() {
            resolvedAssets = embedded
        } else {
            resolvedAssets = ""
            AppLogger.error(.wallpaper, "内嵌 assets 解压失败或超时，wallpaper-wgpu 可能无法正常渲染")
        }

        // 4. 准备 wallpaper-wgpu 二进制路径
        guard let cliURL = Self.resolvedCLIExecutableURL() else {
            print("[WallpaperEngineXBridge] ❌ wallpaper-wgpu 二进制未找到，已搜索所有路径")
            throw WallpaperEngineError.cliNotFound
        }
        print("[WallpaperEngineXBridge] wallpaper-wgpu 路径: \(cliURL.path)")

        // 基础参数（共享给所有屏幕）
        var baseArgs = [resolvedPath]
        if !resolvedAssets.isEmpty {
            baseArgs += ["--assets", resolvedAssets]
            print("[WallpaperEngineXBridge] assets 路径: \(resolvedAssets)")
        } else {
            print("[WallpaperEngineXBridge] ⚠️ assets 为空，未传入 --assets 参数")
        }
        baseArgs += ["--wallpaper", "--background"]

        // 超分辨率模式
        if WaifuXPreferences.shared.bool(forKey: "upscaling_enabled") {
            let percent = WaifuXPreferences.shared.double(forKey: "upscaling_percent")
            let clamped = percent > 0 ? max(30, min(100, Int(percent))) : 70
            baseArgs += ["--upscaling", "\(clamped)"]
            print("[WallpaperEngineXBridge] 超分辨率模式已启用，缩放比例: \(clamped)%")
            if WaifuXPreferences.shared.bool(forKey: "effect_reduction_enabled") {
                baseArgs += ["--effect-reduction"]
                print("[WallpaperEngineXBridge] 性能模式（effect-reduction）已启用")
            }
        }

        // 用户属性覆盖
        let effectiveUserProperties = Self.mergeSceneConfigOverrides(userProperties, wallpaperPath: resolvedPath)
        if let effectiveUserProperties, !effectiveUserProperties.isEmpty {
            print("[WallpaperEngineXBridge] 用户属性已传入")
        }

        // 是否需要启动新进程？（至少有一个屏幕无现有进程才生成新 launchGeneration）
        let needsFreshLaunch = effectiveScreens.contains { screenProcesses[$0.wallpaperScreenIdentifier] == nil }
        // Scene 交接路径不再「旧 renderer 留在前面等新 renderer」：过渡图已经覆盖，
        // 旧场景在过渡图后面直接释放或热重载替换，避免两份场景同时占 GPU 内存。
        let keepsOldRendererUntilReady = preserveExistingRendererUntilReady && sceneHandoff == nil
        let needsPreservedReplacement = keepsOldRendererUntilReady
            && effectiveScreens.contains { screenProcesses[$0.wallpaperScreenIdentifier] != nil }
        if needsFreshLaunch || needsPreservedReplacement {
            launchGeneration &+= 1
        }

        // 原「启动前先写系统桌面并等读回」已由过渡图展示屏障取代（系统壁纸 URL
        // 一致不能证明它盖住了旧动态窗口）。系统壁纸同步仍按原设置在成功路径执行。

        /// 本请求每屏下发的交接命令（show 或热重载），用于就绪判定。
        var sceneHandoffCommands: [String: SceneHandoffCommand] = [:]

        // 5. 遍历目标屏幕 — 每条路径都先尝试热切换，失败或首次则启动新进程
        var anyLaunchFailed = false
        var failedScreenIDs = Set<String>()
        var lastLaunchError: Error?
        // fresh launch 屏的首帧预算基点（spawn 时刻）。热切换屏不进表，
        // waitForScenePresentationReady 对它们用「从现在起算」的默认预算。
        var sceneFreshLaunchBudgetStarts: [String: Date] = [:]

        for screen in effectiveScreens {
            try ensureSetRequestCurrent()
            // 全屏覆盖（含菜单栏条带下方）。Scene 窗口在预热期完全不创建，
            // 宿主确认桌面 poster 生效后才 show；窗口以不透明方式创建
            // （setOpaque=true + alpha=1.0），不再使用 alpha=0.99999 半透明合成
            // （用户实测半透明常驻有性能开销）。代价是壁纸层会被系统挂起，
            // 菜单栏 backdrop 不再跟随场景壁纸重采样。
            let geometry = SceneRendererScreenGeometry(
                windowFrame: screen.frame, backingScaleFactor: screen.backingScaleFactor)
            let cropScreenSize = geometry.cropPixelSize
            let screenID = screen.wallpaperScreenIdentifier

            // ── 情况 A：已有活跃进程且非强制重启 → 写控制文件热切换（不杀进程） ──
            // 若屏幕尺寸已变化（旋转/分辨率切换），跳过热切换，走重启路径更新 --screen。
            if !forceRestart, let existingInfo = screenProcesses[screenID],
               let wcURL = existingInfo.wallpaperControlURL,
               existingInfo.process.isRunning,
               kill(existingInfo.pid, 0) == 0,
               geometry == existingInfo.launchedScreenGeometry,
               // 过渡图已写成系统桌面的屏必须拆掉旧窗口、让真实桌面露出给菜单栏采样，
               // 因此不走热切换，冷启动 --defer-show 新进程。
               !(sceneHandoff?.samplingScreenIDs.contains(screenID) ?? false),
               !(sceneHandoff?.posterScreenIDs.contains(screenID) ?? false),
               sceneHandoff == nil || sceneHandoffSessions[screenID]?.pid == existingInfo.pid {
                print("[WallpaperEngineXBridge] 屏幕 \(screenID) 已有活跃进程 (pid=\(existingInfo.pid))，通过控制文件热切换")

                // ── 调试：打印热切换完整参数 ──
                print("[WallpaperEngineXBridge] 📋 HOT-SWITCH PARAMS:")
                print("[WallpaperEngineXBridge] 📋   screenID=\(screenID) pid=\(existingInfo.pid)")
                print("[WallpaperEngineXBridge] 📋   screen(points)=\(geometry.screenArgument) cropPixels=\(cropScreenSize)")
                print("[WallpaperEngineXBridge] 📋   setWallpaper=\(resolvedPath)")
                print("[WallpaperEngineXBridge] 📋   assets=\(resolvedAssets)")
                print("[WallpaperEngineXBridge] 📋   upscaling=\(WaifuXPreferences.shared.bool(forKey: "upscaling_enabled") ? "enabled" : "disabled")")
                if WaifuXPreferences.shared.bool(forKey: "upscaling_enabled") {
                    let percent = WaifuXPreferences.shared.double(forKey: "upscaling_percent")
                    let clamped = percent > 0 ? max(30, min(100, Int(percent))) : 70
                    print("[WallpaperEngineXBridge] 📋   upscaling_percent=\(clamped)%")
                    print("[WallpaperEngineXBridge] 📋   effect_reduction=\(WaifuXPreferences.shared.bool(forKey: "effect_reduction_enabled"))")
                }
                print("[WallpaperEngineXBridge] 📋   userProperties=\(effectiveUserProperties ?? "nil")")
                // crop/audio 控制文件路径
                print("[WallpaperEngineXBridge] 📋   cropControlURL=\(existingInfo.cropControlURL?.path ?? "nil")")
                print("[WallpaperEngineXBridge] 📋   audioControlURL=\(existingInfo.audioControlURL?.path ?? "nil")")
                print("[WallpaperEngineXBridge] 📋   canvasSizeURL=\(existingInfo.canvasSizeURL?.path ?? "nil")")
                print("[WallpaperEngineXBridge] 📋   wallpaperControlURL=\(wcURL.path)")

                // 准备热切换控制参数（包含超分辨率/性能模式参数）
                let upscalingEnabled = WaifuXPreferences.shared.bool(forKey: "upscaling_enabled")
                let upscalingPercentValue: Int? = upscalingEnabled ? {
                    let percent = WaifuXPreferences.shared.double(forKey: "upscaling_percent")
                    return percent > 0 ? max(30, min(100, Int(percent))) : 70
                }() : nil
                let effectReductionEnabled = upscalingEnabled ? WaifuXPreferences.shared.bool(forKey: "effect_reduction_enabled") : false
                // 性能模式（perfMode）：只影响 effect RT 精度，不影响帧率。
                let perfModeRaw = WaifuXPreferences.shared.string(forKey: "wallpaper_engine_perf_mode") ?? "balanced"
                let perfMode = ["high", "balanced", "power"].contains(perfModeRaw) ? perfModeRaw : "balanced"
                let textGlassMode = Self.resolvedTextGlassMode()
                print("[WallpaperEngineXBridge] 📋   textGlass=\(textGlassMode)")

                // 热切换必须先清除旧裁切和旧 canvas-size，再通知 renderer 加载新壁纸。
                // 否则等待新画布尺寸的任务会把仍可读取的旧文件误判为新场景尺寸，
                // 在固定比例（如 16:9）下写入错误的 crop。
                let cropSettings = DisplayCropSettingsStore.shared.settings(for: screen)
                if let csURL = existingInfo.canvasSizeURL,
                   let known = readCanvasSize(url: csURL) {
                    lastCanvasSizeByScreenID[screenID] = known
                }
                if let ccURL = existingInfo.cropControlURL {
                    // 交接路径：先写与过渡图相同的初始裁剪，首帧与静态图同构，淡出无跳变。
                    let initial = sceneHandoff == nil ? nil : sceneInitialCropLayout(screen: screen, path: resolvedPath)
                    writeCropControl(url: ccURL, crop: initial?.crop, viewport: initial?.viewport,
                                     presentation: initial?.presentation ?? false, tiled: initial?.tiled ?? false,
                                     colorHex: DisplayCropSettingsStore.shared.settings(for: screen).letterboxColorHex)
                }
                if let csURL = existingInfo.canvasSizeURL {
                    invalidateCanvasSizeFile(at: csURL)
                }

                // 热重载命令：带 commandSeq，渲染器接受后清空就绪状态，旧场景的 ready 不会沿用。
                var hotCommand: SceneHandoffCommand?
                if let tx = sceneHandoff, var session = sceneHandoffSessions[screenID],
                   let token = tx.tokens[screenID] {
                    hotCommand = SceneHandoffCommand(
                        sessionID: session.sessionID,
                        commandSeq: session.nextSeq,
                        requestID: tx.requestID,
                        generation: token.generation,
                        contentIdentity: tx.contentIdentity,
                        show: true
                    )
                    session.nextSeq &+= 1
                    sceneHandoffSessions[screenID] = session
                }

                guard writeWallpaperControl(
                    url: wcURL,
                    setWallpaper: resolvedPath,
                    assets: resolvedAssets.isEmpty ? nil : resolvedAssets,
                    setProperties: effectiveUserProperties,
                    upscaling: upscalingEnabled,
                    upscalingPercent: upscalingPercentValue,
                    effectReduction: effectReductionEnabled,
                    perfMode: perfMode,
                    textGlass: textGlassMode,
                    handoff: hotCommand
                ) else {
                    let error = WallpaperEngineError.executionFailed(
                        "无法写入 Scene 壁纸控制文件"
                    )
                    print("[WallpaperEngineXBridge] ❌ 屏幕 \(screenID) 热切换失败: \(error.localizedDescription)")
                    anyLaunchFailed = true
                    failedScreenIDs.insert(screenID)
                    lastLaunchError = error
                    continue
                }

                // 只有控制文件写入成功后才能标记该屏已切到新壁纸。
                screenRenderStates[screenID] = ScreenRenderState(
                    screenID: screenID,
                    screenFingerprint: screen.wallpaperScreenFingerprint,
                    path: resolvedPath,
                    renderKind: renderKind,
                    userProperties: userProperties,
                    cliScreenIndex: renderKind == .web ? Self.legacyCLIScreenIndex(for: screen) : nil
                )
                // 热切换屏没有进程启动边界，首帧预算从写入控制文件后起算
                sceneFreshLaunchBudgetStarts[screenID] = Date()
                if let hotCommand { sceneHandoffCommands[screenID] = hotCommand }
                if let acURL = existingInfo.audioControlURL {
                    writeAudioControl(
                        url: acURL,
                        muted: VideoWallpaperManager.shared.isMuted,
                        paused: isExternalPaused,
                        volume: VideoWallpaperManager.shared.volume(for: screen)
                    )
                }

                // 新壁纸 canvas 尺寸可能不同，等真实尺寸写出后更新 crop。
                if cropSettings.shouldApplyCrop,
                   existingInfo.cropControlURL != nil,
                   let csURL = existingInfo.canvasSizeURL {
                    let canvasSizeURLCopy = csURL
                    let screenIDCopy = screenID
                    cropWaitTasks[screenIDCopy]?.cancel()
                    cropWaitTasks[screenIDCopy] = Task { @MainActor [weak self] in
                        defer { self?.cropWaitTasks.removeValue(forKey: screenIDCopy) }
                        let deadline = Date().addingTimeInterval(5.0)
                        while Date() < deadline {
                            try? await Task.sleep(nanoseconds: 100_000_000)
                            if Task.isCancelled { return }
                            guard let self else { return }
                            guard self.screenProcesses[screenIDCopy]?.pid == existingInfo.pid else { return }
                            if let realSize = self.readCanvasSize(url: canvasSizeURLCopy) {
                                self.lastCanvasSizeByScreenID[screenIDCopy] = realSize
                                if let screen = NSScreen.screens.first(where: {
                                    $0.wallpaperScreenIdentifier == screenIDCopy
                                }) {
                                    self.applyPersistedCrop(for: screen)
                                }
                                print("[WallpaperEngineXBridge] 屏幕 \(screenIDCopy) 热切换后 canvas_size 就绪，crop 已重算")
                                return
                            }
                        }
                        print("[WallpaperEngineXBridge] ⚠️ 屏幕 \(screenIDCopy) 热切换等待 canvas_size 超时，用缓存尺寸恢复 crop")
                        if let self,
                           let screen = NSScreen.screens.first(where: {
                               $0.wallpaperScreenIdentifier == screenIDCopy
                           }) {
                            self.applyPersistedCrop(for: screen)
                        }
                    }
                }

                print("[WallpaperEngineXBridge] ✅ 屏幕 \(screenID) 热切换完成 (pid=\(existingInfo.pid))")
                continue
            }

            // ── 情况 B：首次启动该屏幕 → 清理旧状态后启动新进程 ──
            if let existingInfo = screenProcesses[screenID],
               geometry != existingInfo.launchedScreenGeometry {
                print("[WallpaperEngineXBridge] 屏幕 \(screenID) 几何已变化 (\(existingInfo.launchedScreenGeometry.screenArgument) → \(geometry.screenArgument))，跳过热切换，重启进程")
            }
            print("[WallpaperEngineXBridge] 屏幕 \(screenID) 无活跃进程，准备首次启动")

            // ── 调试：打印首次启动完整参数 ──
            print("[WallpaperEngineXBridge] 📋 FRESH-LAUNCH PARAMS:")
            print("[WallpaperEngineXBridge] 📋   screenID=\(screenID)")
            print("[WallpaperEngineXBridge] 📋   screen(points)=\(geometry.screenArgument) cropPixels=\(cropScreenSize)")
            print("[WallpaperEngineXBridge] 📋   path=\(resolvedPath)")
            print("[WallpaperEngineXBridge] 📋   assets=\(resolvedAssets)")
            print("[WallpaperEngineXBridge] 📋   upscaling=\(WaifuXPreferences.shared.bool(forKey: "upscaling_enabled") ? "enabled" : "disabled")")
            if WaifuXPreferences.shared.bool(forKey: "upscaling_enabled") {
                let up = WaifuXPreferences.shared.double(forKey: "upscaling_percent")
                let cl = up > 0 ? max(30, min(100, Int(up))) : 70
                print("[WallpaperEngineXBridge] 📋   upscaling_percent=\(cl)%")
                print("[WallpaperEngineXBridge] 📋   effect_reduction=\(WaifuXPreferences.shared.bool(forKey: "effect_reduction_enabled"))")
            }
            print("[WallpaperEngineXBridge] 📋   userProperties=\(effectiveUserProperties ?? "nil")")

            if let existingInfo = screenProcesses[screenID] {
                let canPreserve = keepsOldRendererUntilReady
                    && existingInfo.process.isRunning
                    && kill(existingInfo.pid, 0) == 0
                if canPreserve {
                    preservedRenderers[screenID] = PreservedRenderer(
                        info: existingInfo,
                        state: screenRenderStates[screenID]
                    )
                    if let audioControlURL = existingInfo.audioControlURL {
                        writeAudioControl(
                            url: audioControlURL,
                            muted: true,
                            paused: true,
                            volume: 0
                        )
                    }
                    print("[WallpaperEngineXBridge] 屏幕 \(screenID) 保留旧 renderer (pid=\(existingInfo.pid))，等待新 renderer 就绪后切换")
                } else {
                    await stopScreenProcess(screenID)
                    try ensureSetRequestCurrent()
                }
            }

            var perScreenArgs = baseArgs
            perScreenArgs += ["--screen", geometry.screenArgument]

            // 渲染帧率：完全由用户设置（--fps）决定，性能模式不再触碰帧率。
            // perf-mode 只管 effect RT 精度，档位由设置页「性能模式」控件选择
            // （UserDefaults: wallpaper_engine_perf_mode），默认 balanced（全尺寸 effectRT）。
            let userFPS = WaifuXPreferences.shared.double(forKey: "wallpaper_engine_fps")
            let userFPSClamped = userFPS.isFinite ? max(60, min(240, userFPS)) : 60
            let screenMaxFPS = screen.maxRefreshRate
            let effectiveFPS = min(Int(userFPSClamped), screenMaxFPS)
            perScreenArgs += ["--fps", String(effectiveFPS)]
            let perfModeRaw = WaifuXPreferences.shared.string(forKey: "wallpaper_engine_perf_mode") ?? "balanced"
            let perfMode = ["high", "balanced", "power"].contains(perfModeRaw) ? perfModeRaw : "balanced"
            perScreenArgs += ["--perf-mode", perfMode]
            let textGlassMode = Self.resolvedTextGlassMode()
            if textGlassMode != "off" {
                perScreenArgs += ["--text-glass", textGlassMode]
            }
            print("[WallpaperEngineXBridge] 📋   textGlass=\(textGlassMode)")

            // 控制文件路径（首次启动就创建，后续热切换复用）
            let cropControlURL = createCropControlURL(screenID: screenID)
            let canvasSizeURL = createCanvasSizeURL(screenID: screenID)
            let audioControlURL = createAudioControlURL(screenID: screenID)
            let wallpaperControlURL = createWallpaperControlURL(screenID: screenID)
            let immersionControlURL = createImmersionControlURL(screenID: screenID)

            // 初始裁切。优先用画布/视频真实尺寸算居中 cover，避免渲染器默认 Cover 偏一侧。
            let cropSettings = DisplayCropSettingsStore.shared.settings(for: screen)
            let initialLayout: (crop: UnitRect, viewport: UnitRect, presentation: Bool, tiled: Bool)? = {
                guard cropSettings.shouldApplyCrop else { return nil }
                let wallpaperSize = cropWallpaperSize(
                    screen: screen,
                    path: resolvedPath,
                    canvasSizeURL: canvasSizeURL,
                    allowCachedCanvas: false
                )
                let missingCanvasForLegacyFill = wallpaperSize == nil
                    && cropSettings.displayMode == .fill
                    && cropSettings.zoom >= 1
                    && (cropSettings.aspectPreset == .autoFill
                        || (cropSettings.aspectPreset == .custom && cropSettings.customAspect == nil))
                if missingCanvasForLegacyFill {
                    return nil
                }
                let layout = CropLayoutEngine.compute(
                    wallpaperSize: wallpaperSize ?? cropScreenSize,
                    screenSize: cropScreenSize,
                    settings: cropSettings)
                return (crop: layout.wallpaperCropRect, viewport: layout.viewportRect,
                        presentation: cropSettings.displayMode != .fill || cropSettings.zoom < 1, tiled: layout.isTiled)
            }()
            if let l = initialLayout {
                let cr = l.crop
                perScreenArgs += ["--crop", "\(cr.x),\(cr.y),\(cr.w),\(cr.h)"]
                let vp = l.viewport
                let isFullVp = abs(vp.x) < 1e-4 && abs(vp.y) < 1e-4 && abs(vp.w - 1) < 1e-4 && abs(vp.h - 1) < 1e-4
                if !isFullVp {
                    perScreenArgs += ["--crop-viewport", "\(vp.x),\(vp.y),\(vp.w),\(vp.h)"]
                }
                if l.presentation {
                    perScreenArgs += ["--crop-presentation", "--crop-background", Self.cropBackgroundArgument(cropSettings.letterboxColorHex)]
                }
                if l.tiled { perScreenArgs += ["--crop-tiled"] }
                print("[WallpaperEngineXBridge] 初始 crop=\(cr.x),\(cr.y),\(cr.w),\(cr.h) viewport=\(vp.x),\(vp.y),\(vp.w),\(vp.h)")
            }
            writeCropControl(url: cropControlURL, crop: initialLayout?.crop, viewport: initialLayout?.viewport,
                             presentation: initialLayout?.presentation ?? false, tiled: initialLayout?.tiled ?? false,
                             colorHex: cropSettings.letterboxColorHex)
            perScreenArgs += ["--crop-control", cropControlURL.path]
            perScreenArgs += ["--canvas-size-file", canvasSizeURL.path]

            // 音频控制
            let audioVolume = VideoWallpaperManager.shared.volume(for: screen)
            writeAudioControl(url: audioControlURL, muted: VideoWallpaperManager.shared.isMuted, paused: isExternalPaused, volume: audioVolume)
            perScreenArgs += ["--audio-control", audioControlURL.path, "--volume", String(format: "%.4f", audioVolume)]
            if VideoWallpaperManager.shared.isMuted { perScreenArgs += ["--muted"] }
            if isExternalPaused { perScreenArgs += ["--paused"] }

            // ⭐ 壁纸控制文件（热切换入口，必传）
            // 渲染器每 50ms stat 一次这个文件；冷启动若只传路径而不落文件，renderer
            // 从启动第 4 秒起就会持续报「读取壁纸控制文件元数据失败」（错误日志 5 秒
            // 节流），实测单会话 1 小时刷 750 条 WARN、约占日志 43%，而渲染器日志只在
            // 启动时截断，长时间运行会无限增长。这里先写一个空对象占位（渲染器对空
            // dict 的 setWallpaper/setProperties/upscaling 全为 None，走无操作分支），
            // 之后热切换/属性更新再覆写。
            // ── 安全交接（Scene）：过渡图已盖住画面，渲染器以 --defer-show 启动，
            // 启动前就把 show 命令（seq=1）写进控制文件：场景构建完成后在过渡图后方建窗、
            // 提交真实 surface 帧，宿主等到本请求的 GPU 完成凭据才淡出过渡图。
            var freshCommand: SceneHandoffCommand?
            var freshSession: SceneHandoffSession?
            if let tx = sceneHandoff, let token = tx.tokens[screenID] {
                let sessionID = UUID().uuidString
                let statusURL = wallpaperControlURL.deletingPathExtension()
                    .appendingPathExtension("handoff-status.json")
                try? FileManager.default.removeItem(at: statusURL)
                let command = SceneHandoffCommand(
                    sessionID: sessionID,
                    commandSeq: 1,
                    requestID: tx.requestID,
                    generation: token.generation,
                    contentIdentity: tx.contentIdentity,
                    show: true
                )
                freshCommand = command
                freshSession = SceneHandoffSession(pid: 0, sessionID: sessionID, statusURL: statusURL, nextSeq: 2)
                perScreenArgs += [
                    "--defer-show",
                    "--handoff-status", statusURL.path,
                    "--renderer-session", sessionID,
                    "--handoff-request", tx.requestID,
                    "--handoff-generation", String(token.generation),
                    "--content-identity", tx.contentIdentity
                ]
            }
            // 冷启动若只传路径而不落文件，渲染器会持续报元数据失败；没有交接命令时写空对象占位。
            _ = writeWallpaperControl(
                url: wallpaperControlURL,
                setWallpaper: nil,
                assets: nil,
                setProperties: nil,
                handoff: freshCommand
            )
            perScreenArgs += ["--wallpaper-control", wallpaperControlURL.path]

            writeImmersionControl(url: immersionControlURL, enabled: isImmersionModeActive)
            perScreenArgs += ["--immersion-control", immersionControlURL.path]
            if isImmersionModeActive {
                perScreenArgs += ["--immersion"]
            }

            if let effectiveUserProperties, !effectiveUserProperties.isEmpty {
                perScreenArgs += ["--user-properties", effectiveUserProperties]
            }

            print("[WallpaperEngineXBridge] 启动屏幕 \(screenID) 进程: \(cliURL.lastPathComponent) \(perScreenArgs.joined(separator: " "))")

            do {
                let process = try launchRendererProcess(
                    executableURL: cliURL,
                    arguments: perScreenArgs,
                    generation: launchGeneration,
                    screenID: screenID
                )
                let launchedPID = process.process.processIdentifier
                screenProcesses[screenID] = ScreenProcessInfo(
                    pid: launchedPID,
                    process: process.process,
                    generation: launchGeneration,
                    screenID: screenID,
                    logFile: process.logFile,
                    audioControlURL: audioControlURL,
                    cropControlURL: cropControlURL,
                    canvasSizeURL: canvasSizeURL,
                    wallpaperControlURL: wallpaperControlURL,
                    immersionControlURL: immersionControlURL,
                    launchedScreenGeometry: geometry,
                    sceneBudgetStartedAt: Date()
                )
                screenRenderStates[screenID] = ScreenRenderState(
                    screenID: screenID,
                    screenFingerprint: screen.wallpaperScreenFingerprint,
                    path: resolvedPath,
                    renderKind: renderKind,
                    userProperties: userProperties,
                    cliScreenIndex: renderKind == .web ? Self.legacyCLIScreenIndex(for: screen) : nil
                )
                _deinitPIDs.insert(launchedPID)
                sceneFreshLaunchBudgetStarts[screenID] = Date()
                if var session = freshSession, let freshCommand {
                    session = SceneHandoffSession(
                        pid: launchedPID,
                        sessionID: session.sessionID,
                        statusURL: session.statusURL,
                        nextSeq: session.nextSeq
                    )
                    sceneHandoffSessions[screenID] = session
                    sceneHandoffCommands[screenID] = freshCommand
                }
                print("[WallpaperEngineXBridge] ✅ 屏幕 \(screenID) wallpaper-wgpu 已启动 (pid=\(launchedPID))")
                // macOS 27：新进程的桌面窗口可能落在非当前 Space，延迟分拍拉回。
                scheduleRendererWindowVisibilityGuard(pid: launchedPID, screenID: screenID)
                AppLogger.error(.wallpaper, "wallpaper-wgpu 进程已启动", metadata: ["screenID": screenID, "pid": launchedPID, "renderKind": renderKind.rawValue, "screenProcesses": screenProcesses.count])

                // 异步等待 canvas_size 就绪后重算 crop
                if cropSettings.shouldApplyCrop {
                    let canvasSizeURLCopy = canvasSizeURL
                    let genCopy = self.launchGeneration
                    let screenIDCopy = screenID
                    cropWaitTasks[screenIDCopy]?.cancel()
                    cropWaitTasks[screenIDCopy] = Task { @MainActor [weak self] in
                        defer { self?.cropWaitTasks.removeValue(forKey: screenIDCopy) }
                        let deadline = Date().addingTimeInterval(5.0)
                        while Date() < deadline {
                            try? await Task.sleep(nanoseconds: 100_000_000)
                            if Task.isCancelled { return }
                            guard let self else { return }
                            guard self.launchGeneration == genCopy,
                                  self.screenProcesses[screenIDCopy]?.generation == genCopy else { return }
                            if let realSize = self.readCanvasSize(url: canvasSizeURLCopy) {
                                self.lastCanvasSizeByScreenID[screenIDCopy] = realSize
                                if let screen = NSScreen.screens.first(where: {
                                    $0.wallpaperScreenIdentifier == screenIDCopy
                                }) {
                                    self.applyPersistedCrop(for: screen)
                                }
                                print("[WallpaperEngineXBridge] 屏幕 \(screenIDCopy) canvas_size 就绪 (\(Int(realSize.width))×\(Int(realSize.height)))，crop 已按真实尺寸重算并热更新")
                                return
                            }
                        }
                        print("[WallpaperEngineXBridge] ⚠️ 屏幕 \(screenIDCopy) 等待 canvas_size 超时，用缓存尺寸恢复 crop")
                        if let self,
                           let screen = NSScreen.screens.first(where: {
                               $0.wallpaperScreenIdentifier == screenIDCopy
                           }) {
                            self.applyPersistedCrop(for: screen)
                        }
                    }
                }
            } catch {
                print("[WallpaperEngineXBridge] ❌ 屏幕 \(screenID) 启动失败: \(error.localizedDescription)")
                // 过渡模式下旧 renderer 仍然是当前可见内容，不能因为新进程
                // 启动失败而把它的管理记录和控制文件一起删掉。
                if preservedRenderers[screenID] == nil {
                    removeScreenProcess(screenID)
                    screenRenderStates.removeValue(forKey: screenID)
                }
                anyLaunchFailed = true
                failedScreenIDs.insert(screenID)
                lastLaunchError = error
            }
        }

        // 失败文案统一走一次翻译：包架构与机器不符时系统只回
        // 「可执行文件中CPU类型不正确」，用户看不懂，客服每次都要解释一遍。
        let launchFailureText = lastLaunchError.map { WallpaperEngineError.userFacingLaunchFailure($0) }
        let launchFailedByCPUType = lastLaunchError.map { WallpaperEngineError.isCPUTypeMismatch($0) } ?? false

        if anyLaunchFailed && !preservedRenderers.isEmpty {
            await discardPreparedRenderersPreservingOld(preservedRenderers)
            releaseSettingFlag()
            throw WallpaperEngineError.executionFailed(launchFailureText ?? "唤醒后 renderer 启动失败")
        }
        // ── Scene 安全交接（阶段四+五）：等本请求真实窗口首帧 + GPU 完成，再淡出过渡图。
        // 超时 / 失败只进入明确失败态，绝不「超时就放开」让新窗口自然浮上。
        if let tx = sceneHandoff {
            let commands = sceneHandoffCommands.filter { !failedScreenIDs.contains($0.key) }
            var results: [String: SceneHandoffScreenResult] = [:]
            for id in tx.tokens.keys where commands[id] == nil {
                let why = failedScreenIDs.contains(id)
                    ? (lastLaunchError.map { WallpaperEngineError.userFacingLaunchFailure($0) } ?? "渲染进程启动失败")
                    : "未下发交接命令"
                results[id] = .failed(why)
            }
            if !(requireAllTargetScreens && !results.isEmpty) {
                guard let waited = await waitForSceneHandoffReady(
                    tx,
                    commands: commands,
                    budgetStarts: sceneFreshLaunchBudgetStarts,
                    generation: switchGeneration
                ) else {
                    if let superseded = supersededApplyError() { throw superseded }
                    throw WallpaperEngineError.executionFailed("Scene handoff readiness ended without a committed result")
                }
                results.merge(waited) { existing, _ in existing }
            }
            let readyIDs = results.filter { $0.value == .ready }.map(\.key).sorted()
            let failures: [(String, String)] = results.compactMap { id, result in
                if case .failed(let message) = result { return (id, message) }
                return nil
            }.sorted { $0.0 < $1.0 }
            if !failures.isEmpty {
                let detail = failures.map { "\($0.0): \($0.1)" }.joined(separator: "; ")
                // 全局同步：任一屏失败都不开始组淡出；全部屏停新运行时，静态图继续遮盖。
                if requireAllTargetScreens || readyIDs.isEmpty {
                    await abandonSceneRuntime(tx, screenIDs: Array(tx.tokens.keys), reason: detail)
                    sceneHandoffSettled = true
                    endSceneHandoff(tx)
                    throw WallpaperEngineError.executionFailed("静态图已显示，动态场景加载失败（\(detail)）")
                }
                await abandonSceneRuntime(tx, screenIDs: failures.map(\.0), reason: detail)
            }
            _ = await revealSceneHandoff(tx, screenIDs: readyIDs, generation: switchGeneration)
            // 淡出期间被取代：过期动画只清自己的覆盖层，defer 回收新请求没接管的屏。
            if !isSceneHandoffCurrent(tx, generation: switchGeneration) {
                if let superseded = supersededApplyError() { throw superseded }
                throw CancellationError()
            }
            sceneHandoffSettled = true
            endSceneHandoff(tx)
            for id in readyIDs {
                presentedSceneOwners[id] = tx.crossTypeRequest
                if tx.desktopScreenIDs.contains(id), let variant = tx.initialVariant {
                    WallpaperTimeVariantScheduler.shared.notePresentedScene(
                        screenID: id, variant: variant, viaExtension: tx.publishedSourceScreenIDs.contains(id))
                }
            }
        }

        // 全局同步不能把“一块屏成功”当成成功：必须让全局协调器回滚到上一张，
        // 否则会留下部分屏新 Scene、部分屏旧 Scene 的分裂状态。
        if anyLaunchFailed && requireAllTargetScreens {
            updateControlStateFromScreenStates()
            persistState()
            let cpuHint = launchFailedByCPUType ? "（\(WallpaperEngineError.unsupportedIntelCPUDescription)）" : ""
            throw WallpaperEngineError.executionFailed(
                "Scene 壁纸未能同步到所有显示器: \(failedScreenIDs.sorted().joined(separator: ","))\(cpuHint)"
            )
        }

        // 独立屏模式保留部分成功，避免单屏失败影响其它独立显示器。
        if anyLaunchFailed && screenProcesses.isEmpty {
            updateControlStateFromScreenStates()
            persistState()
            throw WallpaperEngineError.executionFailed("所有屏幕 wallpaper-wgpu 启动均失败: \(launchFailureText ?? "未知错误")")
        } else if anyLaunchFailed {
            print("[WallpaperEngineXBridge] ⚠️ 部分屏幕启动失败，但至少有一个屏幕成功")
        }

        if effectiveScreens.count > 1 {
            print("[WallpaperEngineXBridge] 多显示器模式: \(effectiveScreens.count) 个屏幕")
        }

        // wallpaper-wgpu 的热切换是异步读取控制文件。全局同步必须等待每块屏
        // 写出新 canvas_size，才能确认 Scene 已真正完成加载而不是仅写入了意图。
        // 交接路径已用真实首帧凭据判定，不再退回 canvas 文件猜测。
        let verifiedSceneReadiness = requireAllTargetScreens && renderKind == .scene && sceneHandoff == nil
        if verifiedSceneReadiness {
            try await waitForScenePresentationReady(
                path: resolvedPath,
                screens: effectiveScreens,
                generation: switchGeneration,
                freshLaunchBudgetStarts: sceneFreshLaunchBudgetStarts
            )
        }

        let preservesExistingRendererUntilReady = !preservedRenderers.isEmpty
        // renderer 已完成热切换或进程启动。保留旧 renderer 的唤醒恢复还要
        // 完成一次无黑场交接，因此先保持设置锁，避免新的设置请求抢走进程所有权。
        if !preservesExistingRendererUntilReady {
            releaseSettingFlag()
        }
        guard wallpaperSwitchGeneration == switchGeneration else {
            if preservesExistingRendererUntilReady {
                await discardPreparedRenderersPreservingOld(preservedRenderers)
                releaseSettingFlag()
            }
            if let superseded = supersededApplyError() { throw superseded }
            throw CancellationError()
        }

        // 渲染器以「启动即显示」方式拉起，没有延迟显示/下发 show 这一步。
        // 桌面静态底图已在启动前串行设好（`prepareDesktopStaticWallpaper`）；
        // 有旧视频/旧 renderer 时旧内容仍在前面，由下面的 commit 负责拆除。
        guard wallpaperSwitchGeneration == switchGeneration else {
            if preservesExistingRendererUntilReady {
                await discardPreparedRenderersPreservingOld(preservedRenderers)
                releaseSettingFlag()
            }
            if let superseded = supersededApplyError() { throw superseded }
            throw CancellationError()
        }

        if preservesOldWallpaperUntilReady {
            do {
                if !verifiedSceneReadiness {
                    try await waitForScenePresentationReady(
                        path: resolvedPath,
                        screens: effectiveScreens,
                        generation: switchGeneration,
                        freshLaunchBudgetStarts: sceneFreshLaunchBudgetStarts
                    )
                }
            } catch {
                try ensureSetRequestCurrent()
                // 新 Scene 没有形成稳定首帧时继续保留旧视频，并清掉藏在后方的
                // 半初始化 renderer，避免下一次设置误把它当作可热切换的活跃场景。
                for screen in effectiveScreens {
                    await stopScreenProcess(screen.wallpaperScreenIdentifier)
                }
                pendingCrossTypeTransition = nil
                throw error
            }
            try ensureSetRequestCurrent()
            oldWallpaperPresentationHold?.cancel()
            await commitPreparedRendererOverNativeVideo(on: effectiveScreens)
            pendingCrossTypeTransition = nil
        }

        if preservesExistingRendererUntilReady {
            do {
                if !verifiedSceneReadiness {
                    try await waitForScenePresentationReady(
                        path: resolvedPath,
                        screens: effectiveScreens,
                        generation: switchGeneration,
                        freshLaunchBudgetStarts: sceneFreshLaunchBudgetStarts
                    )
                }
            } catch {
                await discardPreparedRenderersPreservingOld(preservedRenderers)
                releaseSettingFlag()
                throw error
            }
            guard wallpaperSwitchGeneration == switchGeneration else {
                await discardPreparedRenderersPreservingOld(preservedRenderers)
                releaseSettingFlag()
                if let superseded = supersededApplyError() { throw superseded }
                throw CancellationError()
            }
            await commitPreparedRenderersReplacingOld(preservedRenderers)
            releaseSettingFlag()
        }

        try ensureSetRequestCurrent()

        updateControlStateFromScreenStates(preferredPath: resolvedPath, preferredKind: renderKind)
        persistState()
        AppLogger.error(.wallpaper, "setWallpaper 完成", metadata: [
            "isControllingExternalEngine": isControllingExternalEngine,
            "activeRenderKind": activeRenderKind?.rawValue ?? "nil",
            "screenProcesses": screenProcesses.count,
            "screenRenderStates": screenRenderStates.keys.sorted().joined(separator: ",")
        ])
        didReachCompletion = true
        ensureRendererHealthLoop()
        for screen in effectiveScreens {
            applyPersistedCrop(for: screen)
        }
        // 清除旧的前台暂停状态，避免 reevaluateCurrentState() 对新启动的渲染器误发 SIGSTOP。
        // 用户之后切走应用时，NSWorkspace app activation 通知会重新施加前台暂停。
        if !preserveAutoPauseState {
            DynamicWallpaperAutoPauseManager.shared.clearForegroundPauseForWallpaperSwitch()
        }
        DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()
        pauseForDisplaySleepIfNeeded()

        // 真实渲染已经启动，UI 可立即结束“设置中”状态。
        // 已有烘焙资源立即同步；关闭自动烘焙时的临时静帧由 companion bake
        // 异步生成，生成后再由其自身的静态承载条件决定是否回写桌面/锁屏。
        let bakedStaticScreens = effectiveScreens.filter { screen in
            screenRenderStates[screen.wallpaperScreenIdentifier]?.path == resolvedPath
        }
        print(
            "[ScenePosterDiag] setWallpaper 成功路径: renderKind=\(renderKind.rawValue) "
                + "effectiveScreens=\(effectiveScreens.count) bakedStaticScreens=\(bakedStaticScreens.count) "
                + "statePaths=[\(screenRenderStates.values.map { ($0.path as NSString).lastPathComponent }.joined(separator: ", "))] "
                + "resolved=\((resolvedPath as NSString).lastPathComponent)"
        )
        // Scene 已在 show 前提交的逐屏过渡图必须保持为系统底图。此时不透明窗口
        // 已显示，改写成通用烘焙封面会重置采样源，却挡住系统重新采样的机会。
        // 只给前置桌面提交未成功的屏保留旧封面同步兜底，不能按整组一刀切。
        let pendingDesktopPosterScreens = bakedStaticScreens.filter { screen in
            !(sceneHandoff?.desktopScreenIDs.contains(screen.wallpaperScreenIdentifier) ?? false)
        }
        scheduleBakedCoverSync(
            path: resolvedPath,
            targetScreens: pendingDesktopPosterScreens
        )
        // 伴生抽帧必须挂在 renderer 的最终成功路径：启动恢复、显示器重连和直接调用
        // `WallpaperEngineXBridge.setWallpaper` 都会绕开 LocalWallpaperApplyService。
        if renderKind == .scene, !bakedStaticScreens.isEmpty {
            let committedDesktopDisplayIDs = Set(bakedStaticScreens.compactMap { screen -> UInt32? in
                guard sceneHandoff?.desktopScreenIDs.contains(screen.wallpaperScreenIdentifier) == true else { return nil }
                return (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            })
            SceneOfflineBakeService.scheduleRealtimeCompanionBake(
                path: resolvedPath,
                targetScreens: bakedStaticScreens,
                reason: "renderer-set",
                desktopSourceAlreadyCommitted: Set(bakedStaticScreens.map(\.wallpaperScreenIdentifier))
                    .isSubset(of: sceneHandoff.map { $0.desktopScreenIDs.union($0.publishedSourceScreenIDs) } ?? []),
                preservingDesktopDisplayIDs: committedDesktopDisplayIDs
            )
        } else {
            print(
                "[ScenePosterDiag] ⚠️ 跳过伴生抽帧调度: renderKind=\(renderKind.rawValue) "
                    + "bakedStaticScreens=\(bakedStaticScreens.isEmpty ? "空(渲染状态path与resolvedPath不匹配?)" : "非空")"
            )
        }

        // 强制恢复之前的焦点应用（wallpaper-wgpu 启动会抢占焦点）
        // 多次延迟尝试确保焦点恢复
        func restoreFocus() {
            if let app = previousApp, !app.isTerminated {
                app.activate(options: [.activateIgnoringOtherApps])
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            restoreFocus()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                restoreFocus()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    restoreFocus()
                }
            }
        }
    }

    /// 刷新当前壁纸的用户属性。
    /// - Parameters:
    ///   - userProperties: 用户属性覆盖 JSON
    ///   - reloadScene: 是否重载当前场景。重置覆盖值时必须重载，
    ///     因为 wallpaper-control 的 setProperties 是局部更新，缺失键会保留旧运行时值。
    func refreshWallpaperProperties(userProperties: String?, reloadScene: Bool = false) async throws {
        if BackgroundRuntimeRole.isRemoteUI { _ = try await BackgroundRuntimeBridge.request("engine.properties", ["properties": userProperties, "reload": reloadScene]); return }

        guard let path = lastWallpaperPath else {
            print("[WallpaperEngineXBridge] ❌ refreshWallpaperProperties: lastWallpaperPath 为空，没有正在运行的壁纸")
            throw WallpaperEngineError.executionFailed("没有正在运行的壁纸")
        }
        guard isControllingExternalEngine, activeRenderKind == .scene else {
            print("[WallpaperEngineXBridge] ❌ refreshWallpaperProperties: 当前壁纸不是场景类型 (isControllingExternalEngine=\(isControllingExternalEngine), activeRenderKind=\(String(describing: activeRenderKind)))")
            throw WallpaperEngineError.executionFailed("当前壁纸不是场景类型")
        }
        print("[WallpaperEngineXBridge] refreshWallpaperProperties: 刷新壁纸属性 path=\(path) reloadScene=\(reloadScene)")
        let screens = activeTargetScreens().filter { screen in
            let screenID = screen.wallpaperScreenIdentifier
            let fingerprint = screen.wallpaperScreenFingerprint
            let state = screenRenderStates[screenID] ?? screenRenderStates.values.first { $0.screenFingerprint == fingerprint }
            return state?.path == path || screenRenderStates.isEmpty
        }

        // wallpaper-control 的 setProperties 是局部更新：缺失的键会保留
        // renderer 当前值。因此删除覆盖项（重置默认值）不能只写一个空/部分
        // properties 字典，必须让 renderer 从 scene.json/project.json 重新构建。
        // 复用 setWallpaper 的同路径热切换分支，保留多屏、crop 和状态收尾逻辑。
        if reloadScene {
            try await setWallpaper(
                path: path,
                targetScreens: screens.isEmpty ? nil : screens,
                userProperties: userProperties
            )
            return
        }

        // 普通单项修改仍走控制文件局部热更新，避免重建场景。
        var anyWritten = false
        for screen in screens {
            let screenID = screen.wallpaperScreenIdentifier
            guard let info = screenProcesses[screenID], let wcURL = info.wallpaperControlURL else {
                print("[WallpaperEngineXBridge] ⚠️ 屏幕 \(screenID) 无 wallpaperControlURL，无法热更新属性")
                continue
            }
            // 合并用户属性（含场景配置覆盖 __-prefixed）
            let effectiveProperties = Self.mergeSceneConfigOverrides(userProperties, wallpaperPath: path)
            writeWallpaperControl(url: wcURL, setWallpaper: nil, assets: nil, setProperties: effectiveProperties)
            print("[WallpaperEngineXBridge] ✅ 屏幕 \(screenID) 属性已通过控制文件热更新")
            anyWritten = true
        }
        if anyWritten {
            // 热更新不经过 setWallpaper/recordRenderState，必须手动同步快照，
            // 否则唤醒/重插/屏变化恢复会用改属性之前的旧 userProperties 重启进程，
            // 高级设置(__-prefixed)覆盖全靠 setWallpaper 内部 merge 事后补救。
            updateUserPropertiesInStates(path: path, userProperties: userProperties)
        }
        if !anyWritten {
            print("[WallpaperEngineXBridge] ⚠️ refreshWallpaperProperties: 无活跃进程可更新，回退到重启方式")
            try await setWallpaper(
                path: path,
                targetScreens: screens.isEmpty ? nil : screens,
                userProperties: userProperties
            )
        }
    }

    // MARK: - 暂停 / 恢复 / 停止

    private func logRendererSignal(
        _ action: String,
        screenID: String,
        pid: pid_t,
        signalName: String,
        result: Int32,
        reason: String = "unspecified",
        caller: String = #function,
        line: Int = #line
    ) {
        AppLogger.error(.wallpaper, "WallpaperEngineX renderer \(action) signal", metadata: [
            "screenID": screenID,
            "pid": pid,
            "signal": signalName,
            "result": result,
            "reason": reason,
            "caller": caller,
            "line": line,
            "settingWallpaper": isSettingWallpaper,
            "displayAsleep": isDisplayAsleep,
            "screenLocked": VideoWallpaperManager.shared.isScreenLocked,
            "autoPausedScreens": DynamicWallpaperAutoPauseManager.shared.autoPausedScreenIDsForRotation.sorted().joined(separator: ","),
            "pidAlive": kill(pid, 0) == 0,
            "perScreenPaused": perScreenPausedScreenIDs.sorted().joined(separator: ",")
        ])
    }

    /// 渲染器运行期健康巡检：每 10s 对每个活跃 scene 渲染器做两项检查——
    /// ① 进程被外部 SIGSTOP（我方未暂停）→ SIGCONT 恢复并留痕；
    /// ② 残留静态 overlay 窗口盖在活跃渲染器上 → 收掉并留痕。
    /// 之前 +3s 一次性校验只覆盖启动瞬间，运行期发生的冻结完全无感知。
    private func ensureRendererHealthLoop() {
        guard rendererHealthLoop == nil else { return }
        rendererHealthLoop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard let self, !Task.isCancelled else { return }
                await self.auditRendererHealth()            }
        }
    }

    private func auditRendererHealth() async {
        // 先补意外死亡的 scene 渲染器：这一步和下面的活进程巡检互不重叠，
        // 死进程早就从 screenProcesses 里被清掉，只能靠自愈队列找回来。
        attemptPendingSceneRecoveries()
        let screenLocked = VideoWallpaperManager.shared.isScreenLocked


        for (screenID, info) in screenProcesses {
            guard screenRenderStates[screenID]?.renderKind == .scene else { continue }
            guard kill(info.pid, 0) == 0 else { continue }
            let pausedByUs = isExternalPaused || perScreenPausedScreenIDs.contains(screenID)

            if !pausedByUs, Self.isProcessStopped(pid: info.pid) {
                let result = kill(info.pid, SIGCONT)
                logRendererHealth("sigcont", screenID: screenID, message: "Renderer externally stopped; SIGCONT sent", metadata: [
                    "pid": info.pid,
                    "result": result
                ])
                continue
            }
            guard !pausedByUs else { continue }

            if !screenLocked,
               let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }),
               hasLivePresentation(on: screen),
               StaticImageWallpaperOverlayManager.shared.hasOverlayWindow(for: screen) {
                StaticImageWallpaperOverlayManager.shared.hide(for: screen)
                logRendererHealth("overlay", screenID: screenID, message: "Static overlay above live renderer hidden", metadata: [
                    "pid": info.pid
                ])
            }
        }
    }

    private func logRendererHealth(_ kind: String, screenID: String, message: String, metadata: [String: Any]) {
        let key = "\(kind):\(screenID)"
        if let last = rendererHealthLogAt[key], Date().timeIntervalSince(last) < 60 { return }
        rendererHealthLogAt[key] = Date()
        AppLogger.error(.wallpaper, message, metadata: metadata)
    }

    // MARK: - Scene 渲染器自愈

    /// 把一次意外退出排进自愈队列。同一块屏在退避窗口内复用同一条记录，
    /// 避免"崩溃 → 重建 → 再崩溃"把进程表刷爆。
    private func enqueueSceneRecovery(screenID: String, state: ScreenRenderState, cause: String) {
        let now = Date()
        var record: PendingSceneRecovery
        if var existing = pendingSceneRecoveries[screenID] {
            existing.path = state.path
            existing.userProperties = state.userProperties
            if now.timeIntervalSince(existing.windowStart) >= sceneRecoveryWindow {
                existing.attempts = 0
                existing.windowStart = now
                existing.nextAttemptAt = now.addingTimeInterval(sceneRecoveryBackoff[0])
            }
            record = existing
        } else {
            record = PendingSceneRecovery(
                path: state.path,
                userProperties: state.userProperties,
                attempts: 0,
                windowStart: now,
                nextAttemptAt: now.addingTimeInterval(sceneRecoveryBackoff[0])
            )
        }
        pendingSceneRecoveries[screenID] = record
        AppLogger.error(.wallpaper, "Scene 渲染器意外退出，已排队自愈重建", metadata: [
            "screenID": screenID,
            "cause": cause,
            "path": state.path,
            "attemptsThisWindow": record.attempts,
            "retryAfterSeconds": Int(max(0, record.nextAttemptAt.timeIntervalSince(now)))
        ])
    }

    /// 由 10s 健康巡检驱动：把到期的自愈记录重建成新的渲染进程。
    ///
    /// 重建必须串行。`setWallpaper` 会用 `wallpaperSwitchGeneration` 顶掉前一次调用，
    /// 多屏同时重建时并发 Task 会互相取消，所以统一交给 `sceneRecoveryTask` 排队。
    private func attemptPendingSceneRecoveries() {
        guard !pendingSceneRecoveries.isEmpty, sceneRecoveryTask == nil else { return }
        guard !isSettingWallpaper, !isTerminating else { return }
        guard !VideoWallpaperManager.shared.isScreenLocked else { return }
        let now = Date()

        var dueScreens: [String] = []
        for (screenID, record) in pendingSceneRecoveries {
            // 已有新进程接替 → 记录作废。
            guard screenProcesses[screenID] == nil, screenRenderStates[screenID] == nil else {
                pendingSceneRecoveries.removeValue(forKey: screenID)
                continue
            }
            // 用户主动暂停的屏不拉起来：暂停期间进程死掉属于预期内，拉起会违背暂停意图。
            guard !isExternalPaused,
                  !perScreenPausedScreenIDs.contains(screenID),
                  !displaySleepPausedScreenIDs.contains(screenID) else {
                pendingSceneRecoveries.removeValue(forKey: screenID)
                continue
            }
            var updated = record
            if now.timeIntervalSince(record.windowStart) >= sceneRecoveryWindow {
                updated.attempts = 0
                updated.windowStart = now
                updated.nextAttemptAt = now.addingTimeInterval(sceneRecoveryBackoff[0])
                pendingSceneRecoveries[screenID] = updated
            }
            guard updated.attempts < sceneRecoveryBackoff.count else {
                // 本窗口内已重建 3 次仍然死，停手等下一个窗口，避免坏壁纸无限重启。
                updated.nextAttemptAt = updated.windowStart.addingTimeInterval(sceneRecoveryWindow)
                pendingSceneRecoveries[screenID] = updated
                continue
            }
            guard now >= updated.nextAttemptAt else { continue }
            guard NSScreen.screens.contains(where: { $0.wallpaperScreenIdentifier == screenID }) else {
                // 屏不在线（合盖 / 外接拔掉），等它回来再重建。
                continue
            }
            updated.attempts += 1
            updated.nextAttemptAt = now.addingTimeInterval(
                sceneRecoveryBackoff[min(updated.attempts, sceneRecoveryBackoff.count) - 1]
            )
            pendingSceneRecoveries[screenID] = updated
            dueScreens.append(screenID)
        }

        guard !dueScreens.isEmpty else { return }
        sceneRecoveryTask = Task { @MainActor [weak self] in
            defer { self?.sceneRecoveryTask = nil }
            for screenID in dueScreens {
                guard let self, !self.isTerminating else { return }
                guard let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) else {
                    continue
                }
                await self.performSceneRecovery(screenID: screenID, screen: screen)
            }
        }
    }

    /// 重建一屏 scene 渲染器。参数口径与唤醒恢复保持一致，避免两条路径行为分叉。
    private func performSceneRecovery(screenID: String, screen: NSScreen) async {
        guard !isSettingWallpaper, !isTerminating else { return }
        guard let record = pendingSceneRecoveries[screenID] else { return }
        guard FileManager.default.fileExists(atPath: record.path) else {
            AppLogger.error(.wallpaper, "Scene 渲染器自愈跳过：壁纸路径不可读", metadata: [
                "screenID": screenID,
                "path": record.path,
                "attemptsThisWindow": record.attempts
            ])
            return
        }
        let userProperties = Self.mergeSceneConfigOverrides(
            record.userProperties ?? SceneWallpaperPropertiesService.propertiesOverrideJSON(for: record.path),
            wallpaperPath: record.path
        )
        AppLogger.error(.wallpaper, "Scene 渲染器自愈重建开始", metadata: [
            "screenID": screenID,
            "attemptsThisWindow": record.attempts,
            "path": record.path
        ])
        do {
            try await setWallpaper(
                path: record.path,
                targetScreens: [screen],
                userProperties: userProperties,
                forceRestart: true,
                preserveAutoPauseState: true
            )
            pendingSceneRecoveries.removeValue(forKey: screenID)
            AppLogger.error(.wallpaper, "Scene 渲染器自愈重建完成", metadata: [
                "screenID": screenID,
                "attemptsThisWindow": record.attempts
            ])
        } catch is CancellationError {
            return
        } catch {
            AppLogger.error(.wallpaper, "Scene 渲染器自愈重建失败", metadata: [
                "screenID": screenID,
                "attemptsThisWindow": record.attempts,
                "error": error.localizedDescription
            ])
        }
    }

    /// 进程是否处于 SIGSTOP（T）状态。p_stat: SSTOP = 4。
    private static func isProcessStopped(pid: pid_t) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return false }
        return info.kp_proc.p_stat == 4
    }

    /// 暂停渲染（发送 SIGSTOP）
    func pauseWallpaper(reason: String = "manual", caller: String = #function, line: Int = #line) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("engine.pause", [:]); return }

        if screenRenderStates.values.contains(where: { $0.renderKind == .web }) || activeRenderKind == .web {
            // web 渲染由旧 CLI 的 daemon 持有，必须通过其 IPC 暂停
            sendLegacyWebPlaybackCommand("pause", to: webRenderScreenIDs)
            sendAudioControlToWebDaemon(
                muted: VideoWallpaperManager.shared.isMuted,
                volume: VideoWallpaperManager.shared.volume
            )
        }
        guard isControllingExternalEngine else { return }
        isExternalPaused = true
        if reason == "manual" { webCoveragePauses.removeAll() }
        perScreenPausedScreenIDs.formUnion(managedRenderScreenIDs)
        updateRendererAudioControls(paused: true)
        // 暂停时释放 SCK / MediaRemote；恢复时由 resumeWallpaper 根据当前壁纸重启
        if audioRelayActiveForCurrentWallpaper {
            wasAudioRelayActiveBeforePause = true
            stopAudioRelayIfActive()
        }
        if mediaRelayActiveForCurrentWallpaper {
            wasMediaRelayActiveBeforePause = true
            stopMediaRelayIfActive()
        }
        // FIX: 使用 PID 快照立即发送 SIGSTOP，避免与 setWallpaper 竞争导致新进程被误暂停。
        // 原代码使用 asyncAfter(delay: 0.15) 延迟发送 SIGSTOP，如果在此期间 setWallpaper
        // 启动了新进程，延迟闭包中的 self.screenProcesses 可能包含新进程，导致新进程被错误暂停。
        let currentPIDs = screenProcesses.mapValues { $0.pid }
        for (screenID, pid) in currentPIDs {
            if activeDesktopSamples[screenID] == pid { continue }
            let result = kill(pid, SIGSTOP)
            print("[WallpaperEngineXBridge] 暂停渲染 屏幕 \(screenID) (pid=\(pid))")
            logRendererSignal(
                "pause",
                screenID: screenID,
                pid: pid,
                signalName: "SIGSTOP",
                result: result,
                reason: reason, caller: caller, line: line
            )
        }
    }

    /// 恢复渲染（发送 SIGCONT）
    func resumeWallpaper() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("engine.resume", [:]); return }

        if screenRenderStates.values.contains(where: { $0.renderKind == .web }) || activeRenderKind == .web {
            sendLegacyWebPlaybackCommand("resume", to: webRenderScreenIDs)
            // 页面恢复播放前补发宿主音频闸门，不能由 Web 自己的播放按钮解除静音。
            sendAudioControlToWebDaemon(
                muted: VideoWallpaperManager.shared.isMuted,
                volume: VideoWallpaperManager.shared.volume
            )
        }
        guard isControllingExternalEngine else { return }
        for (screenID, info) in screenProcesses {
            let result = kill(info.pid, SIGCONT)
            print("[WallpaperEngineXBridge] 恢复渲染 屏幕 \(screenID) (pid=\(info.pid))")
            logRendererSignal(
                "resume",
                screenID: screenID,
                pid: info.pid,
                signalName: "SIGCONT",
                result: result
            )
        }
        perScreenPausedScreenIDs.removeAll()
        isExternalPaused = false
        WallpaperTimeVariantScheduler.shared.resumePendingSamples()
        updateRendererAudioControls(paused: false)
        // 恢复前是否启用过 relay → 根据当前壁纸的 project.json 重新检测启动
        if wasAudioRelayActiveBeforePause || wasMediaRelayActiveBeforePause, let path = lastWallpaperPath {
            ensureAudioRelayMatchesActiveWallpaper(projectRoot: path)
        } else if wasAudioRelayActiveBeforePause || wasMediaRelayActiveBeforePause {
            ensureAudioRelayMatchesActiveWallpaper()
        }
        wasAudioRelayActiveBeforePause = false
        wasMediaRelayActiveBeforePause = false
    }

    /// 按屏幕暂停追踪：通过 per-screen API 暂停的屏幕 ID
    /// 与全局 `isExternalPaused` 独立，用于支持 AutoPauseManager 按屏幕暂停/恢复外部引擎
    private var webCoveragePauses: Set<String> = []
    private var perScreenPausedScreenIDs: Set<String> = [] {
        didSet { webCoveragePauses.formIntersection(perScreenPausedScreenIDs) }
    }

    private var managedRenderScreenIDs: Set<String> {
        let onlineIDs = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier))
        let onlineFingerprints = Set(NSScreen.screens.map(\.wallpaperScreenFingerprint))
        let fromStates = Set(screenRenderStates.compactMap { screenID, state -> String? in
            if onlineIDs.contains(screenID) { return screenID }
            if onlineFingerprints.contains(state.screenFingerprint) {
                return NSScreen.screens.first {
                    $0.wallpaperScreenFingerprint == state.screenFingerprint
                }?.wallpaperScreenIdentifier
            }
            return nil
        })
        let screenIDs = Set(screenProcesses.keys).union(fromStates).intersection(onlineIDs)
        if !screenIDs.isEmpty { return screenIDs }
        return targetScreenIDs.intersection(onlineIDs)
    }

    private var webRenderScreenIDs: Set<String> {
        let onlineIDs = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier))
        let onlineFingerprints = Set(NSScreen.screens.map(\.wallpaperScreenFingerprint))
        let screenIDs = Set(screenRenderStates.compactMap { screenID, state -> String? in
            guard state.renderKind == .web else { return nil }
            if onlineIDs.contains(screenID) { return screenID }
            if onlineFingerprints.contains(state.screenFingerprint),
               let liveID = NSScreen.screens.first(where: {
                   $0.wallpaperScreenFingerprint == state.screenFingerprint
               })?.wallpaperScreenIdentifier {
                return liveID
            }
            return nil
        })
        if !screenIDs.isEmpty {
            return screenIDs
        }
        return activeRenderKind == .web ? targetScreenIDs.intersection(onlineIDs) : []
    }

    /// 同一槽位的客户端必须串行：先发出的 pause 也可能晚于后发的 resume / set 到达。
    @discardableResult
    private func enqueueWebCommand(at index: Int, _ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = pendingWebCommands[index]?.task
        let id = UUID()
        let task = Task { @MainActor in
            await previous?.value
            if !self.isTerminating { await operation() }
            if self.pendingWebCommands[index]?.id == id { self.pendingWebCommands[index] = nil }
        }
        pendingWebCommands[index] = (id, task)
        return task
    }

    private func sendLegacyWebPlaybackCommand(_ command: String, to screenIDs: Set<String>) {
        for screenID in screenIDs {
            guard let binding = webSlots.binding(for: screenID), !binding.wasDisconnected else { continue }
            enqueueWebCommand(at: binding.index) {
                guard self.webSlots.binding(for: screenID) == binding,
                      self.perScreenPausedScreenIDs.contains(screenID) == (command == "pause"),
                      let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }),
                      WallpaperScreenIdentity.fingerprintsMatch(binding.fingerprint, screen.wallpaperScreenFingerprint)
                else { return }
                _ = try? await Self.runLegacyCLIClientCommand([command, String(binding.index)], timeoutSeconds: 6)
            }
        }
    }

    /// set 之后 daemon 的字典以当时使用的索引为键，主屏或焦点变化不会重排它。
    private func boundWebIndex(for screen: NSScreen) -> Int? {
        guard let binding = webSlots.binding(for: screen.wallpaperScreenIdentifier),
              !binding.wasDisconnected,
              WallpaperScreenIdentity.fingerprintsMatch(binding.fingerprint, screen.wallpaperScreenFingerprint)
        else { return nil }
        return binding.index
    }

    /// 先同步撤销所有权。同槽的后续 set 必须等 stop 客户端退出，避免迟到的命令拆掉新窗口。
    @discardableResult
    private func stopWebSlot(for screenID: String) -> Task<Void, Never>? {
        guard let binding = webSlots.binding(for: screenID), webSlots.release(binding) else { return nil }
        let index = binding.index
        return enqueueWebCommand(at: index) {
            guard Self.activeWebDaemonPID() != nil else { return }
            let status = try? await Self.runLegacyCLIClientCommand(["stop-screen", String(index)], timeoutSeconds: 6)
            if status != 0 {
                AppLogger.warn(.wallpaper, "Web 按屏停止失败", metadata: ["screenID": screenID, "index": index])
            }
        }
    }

    private func updateExternalPausedStateFromPerScreenPauses() {
        let managedScreenIDs = managedRenderScreenIDs
        guard !managedScreenIDs.isEmpty else { return }

        let allManagedScreensPaused = managedScreenIDs.isSubset(of: perScreenPausedScreenIDs)
        guard isExternalPaused != allManagedScreensPaused else { return }

        isExternalPaused = allManagedScreensPaused
        updateRendererAudioControls(paused: allManagedScreensPaused)

        if allManagedScreensPaused {
            if audioRelayActiveForCurrentWallpaper {
                wasAudioRelayActiveBeforePause = true
                stopAudioRelayIfActive()
            }
            if mediaRelayActiveForCurrentWallpaper {
                wasMediaRelayActiveBeforePause = true
                stopMediaRelayIfActive()
            }
        } else if wasAudioRelayActiveBeforePause || wasMediaRelayActiveBeforePause, let path = lastWallpaperPath {
            ensureAudioRelayMatchesActiveWallpaper(projectRoot: path)
            wasAudioRelayActiveBeforePause = false
            wasMediaRelayActiveBeforePause = false
        }
    }

    /// 暂停指定屏幕的渲染（scene：SIGSTOP；web：按屏 IPC）
    func pauseWallpaper(for screenID: String, reason: String = "manual", caller: String = #function, line: Int = #line) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("engine.screenPause", ["id": screenID]); return }

        guard isControllingExternalEngine else { return }

        // 幂等闸（只针对 scene 进程）：
        // 自动暂停的 3s 轮询每一轮都会对同一批屏再走一次这里，而重复 kill(SIGSTOP)
        // 不改变任何状态，却要额外做一次 kill(pid, 0) 探活并写一条 ERROR —— 单个
        // 渲染器启动后 3 分钟内能刷 60+ 条，通知风暴时一秒可达 300+ 条（实测
        // 2026-10-17T05:51:32 一秒 359 条）。
        //
        // 判据必须用「进程真的处于 T 状态」而不是只信 perScreenPausedScreenIDs：
        // 登记表与真实状态会短暂不一致（setWallpaper 里会先 SIGCONT 让进程能读
        // 热切换文件），只信登记表会把「登记了但进程还在跑」误判成已暂停而永不重试。
        //
        // web 屏没有 screenProcesses 条目，落不到这段，因此不会漏发下面的 IPC pause。
        if perScreenPausedScreenIDs.contains(screenID),
           let running = screenProcesses[screenID],
           Self.isProcessStopped(pid: running.pid) {
            return
        }

        // scene：有独立 wallpaper-wgpu 进程，按屏 SIGSTOP
        if let info = screenProcesses[screenID] {
            if activeDesktopSamples[screenID] == info.pid {
                // Freeze only after this same window has returned. A resume
                // during the hold removes the intent before it can fire.
                perScreenPausedScreenIDs.insert(screenID)
                updateExternalPausedStateFromPerScreenPauses()
                return
            }
            let result = kill(info.pid, SIGSTOP)
            perScreenPausedScreenIDs.insert(screenID)
            print("[WallpaperEngineXBridge] 暂停渲染 屏幕 \(screenID) (pid=\(info.pid))")
            logRendererSignal(
                "pause",
                screenID: screenID,
                pid: info.pid,
                signalName: "SIGSTOP",
                result: result,
                reason: reason, caller: caller, line: line
            )
            updateExternalPausedStateFromPerScreenPauses()
            return
        }

        // web：无独立 scene 进程，但 targetScreenIDs / screenRenderStates 标记该屏有 web 壁纸
        guard isManaging(screenID: screenID) else { return }
        let isWebOnScreen = screenRenderStates[screenID]?.renderKind == .web
            || (activeRenderKind == .web && targetScreenIDs.contains(screenID))
        guard isWebOnScreen else { return }

        if reason == "window-coverage", !perScreenPausedScreenIDs.contains(screenID) { webCoveragePauses.insert(screenID) }
        if reason == "manual" { webCoveragePauses.remove(screenID) }
        perScreenPausedScreenIDs.insert(screenID)
        print("[WallpaperEngineXBridge] 暂停 web 渲染 屏幕 \(screenID)")
        sendLegacyWebPlaybackCommand("pause", to: [screenID])
        updateExternalPausedStateFromPerScreenPauses()
    }

    /// 恢复指定屏幕的渲染（scene：SIGCONT；web：按屏 IPC）
    func resumeWallpaper(for screenID: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("engine.screenResume", ["id": screenID]); return }

        guard isControllingExternalEngine else { return }

        if let info = screenProcesses[screenID] {
            let result = kill(info.pid, SIGCONT)
            perScreenPausedScreenIDs.remove(screenID)
            print("[WallpaperEngineXBridge] 恢复渲染 屏幕 \(screenID) (pid=\(info.pid))")
            logRendererSignal(
                "resume",
                screenID: screenID,
                pid: info.pid,
                signalName: "SIGCONT",
                result: result
            )
            updateExternalPausedStateFromPerScreenPauses()
            WallpaperTimeVariantScheduler.shared.resumePendingSamples()
            return
        }

        guard isManaging(screenID: screenID) else { return }
        perScreenPausedScreenIDs.remove(screenID)
        print("[WallpaperEngineXBridge] 恢复 web 渲染 屏幕 \(screenID)")

        sendLegacyWebPlaybackCommand("resume", to: [screenID])
        updateExternalPausedStateFromPerScreenPauses()
    }

    /// 用户主动单屏关闭（状态栏菜单）：scene 终止该屏 wallpaper-wgpu 进程；
    /// web 按屏 IPC 拆除该屏 WKWebView 窗口（daemon 保持运行）。
    /// 与断屏保留 orphan 恢复态不同：主动关闭会删除该屏 render state，
    /// 重插显示器 / 重启 App 后不再自动恢复该屏，其余屏幕不受影响。
    func stopWallpaper(forScreenID screenID: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("engine.screenStop", ["id": screenID]); return }

        // 过渡图可能是失败回退后唯一的覆盖层，即使已不再控制外部引擎也要收掉。
        invalidateWakeRecovery(screenIDs: [screenID])
        releaseSceneHandoff(screenIDs: [screenID], reason: "stopWallpaper(forScreenID:)")
        guard isControllingExternalEngine else { return }

        let isManagedScreen = screenProcesses[screenID] != nil
            || screenRenderStates[screenID] != nil
            || targetScreenIDs.contains(screenID)
        guard isManagedScreen else {
            print("[WallpaperEngineXBridge] stopWallpaper(forScreenID): 屏幕 \(screenID) 无 WE 壁纸，跳过")
            return
        }

        if screenProcesses[screenID] != nil {
            // scene：独立进程。stopScreenProcess 会级联清理该屏 render state、
            // 重算控制标志（isControllingExternalEngine/targetScreenIDs 等）并持久化。
            Task { await stopScreenProcess(screenID) }
        } else {
            // web：daemon 保持运行，仅按屏停止；Host 侧对称清理状态。
            stopWebSlot(for: screenID)
            screenRenderStates.removeValue(forKey: screenID)
            removeScreenProcess(screenID)
            updateControlStateFromScreenStates()
            persistState()
            processPendingTermination()
        }

        perScreenPausedScreenIDs.remove(screenID)
        displaySleepPausedScreenIDs.remove(screenID)
        renderStateChangeCount &+= 1
        updateExternalPausedStateFromPerScreenPauses()

        // 全部屏关闭 → 对齐全局关闭收尾：停 web daemon 与音频/媒体 relay。
        // （stop client 自身可能再 fork daemon，kill 兜底按 PID 清掉，顺序执行）
        if !isControllingExternalEngine {
            isExternalPaused = false
            perScreenPausedScreenIDs.removeAll()
            stopAudioRelayIfActive()
            stopMediaRelayIfActive()
            Task {
                try? await Self.runLegacyCLIClientCommand(["stop"])
                await Self.killLegacyDaemonIfRunning(waitForExit: false)
            }
        }
    }

    /// 指定屏幕当前是否已由全局或按屏策略暂停。
    func isPaused(screenID: String) -> Bool {
        if BackgroundRuntimeRole.isRemoteUI { return remoteScreens[screenID]?["paused"] as? Bool ?? false }
        return isExternalPaused || perScreenPausedScreenIDs.contains(screenID)
    }

    /// 检查指定 screenID 是否被外部引擎管理（有 scene 进程，或在 target / renderStates 中）
    func isManaging(screenID: String) -> Bool {
        if BackgroundRuntimeRole.isRemoteUI { return remoteScreens[screenID] != nil }
        if screenProcesses[screenID] != nil { return true }
        if targetScreenIDs.contains(screenID) { return true }
        if screenRenderStates[screenID] != nil { return true }
        return false
    }

    func setMuted(_ muted: Bool) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("engine.muted", ["muted": muted]); return }

        updateRendererAudioControls(muted: muted)
        if isCurrentWallpaperWeb {
            let vol = muted ? nil : VideoWallpaperManager.shared.volume
            sendAudioControlToWebDaemon(muted: muted, volume: vol)
        }
    }

    func setVolume(_ volume: Double, for targetScreen: NSScreen? = nil, unmute: Bool = false) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("engine.volume", ["volume": volume, "screen": targetScreen, "unmute": unmute]); return }

        if unmute {
            // 调用方已存好每屏音量；全局解除静音时按各屏原值恢复，不覆盖其它屏。
            updateRendererAudioControls(muted: false)
        } else {
            updateRendererAudioControls(volume: volume, targetScreen: targetScreen)
        }
        if isCurrentWallpaperWeb {
            // 用同一条 IPC 恢复声音并设置音量，避免分开发送被乱序处理或回写旧全局音量。
            sendAudioControlToWebDaemon(muted: unmute ? false : nil, volume: volume)
        }
    }

    /// 通过 Unix Socket 直接向 wallpaperengine-cli daemon 发送音频控制 IPC
    private func sendAudioControlToWebDaemon(muted: Bool?, volume: Double?, screen: Int? = nil) {
        let socketPath = "/tmp/wallpaperengine-cli.sock"
        let msg = WebDaemonAudioMessage(command: "audioControl", muted: muted, volume: volume, screen: screen)
        guard let data = try? JSONEncoder().encode(msg) else { return }

        // 整段 socket I/O 丢到后台队列：
        // 1) 必须 recv "OK" 再 close（否则 daemon sendResponse 会触发 SIGPIPE 干掉整个 daemon），
        // 2) 但 @MainActor 上调用 recv 会阻塞 UI（最坏 2s），所以离开主线程执行。
        // 静音/音量切换的 IPC 是 fire-and-forget 语义，调用方不需要立即知道结果。
        DispatchQueue.global(qos: .userInitiated).async {
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            strncpy(&addr.sun_path, socketPath, MemoryLayout.size(ofValue: addr.sun_path) - 1)

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return }
            defer { close(fd) }

            // 给 recv 设短超时，daemon 正常会立即回 "OK"（<1ms）；2s 兜底防止后台队列长期占用线程
            var rcvTimeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcvTimeout, socklen_t(MemoryLayout<timeval>.size))

            let size = MemoryLayout<sockaddr_un>.size
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(size))
                }
            }
            guard connected == 0 else { return }

            var length = UInt32(data.count)
            let payload = Data(bytes: &length, count: MemoryLayout<UInt32>.size) + data
            let sent = payload.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, payload.count, 0) }
            guard sent == payload.count else { return }

            // 必须读完 daemon 的 "OK" 再 close，否则对端 sendResponse 会写到已关闭的 socket：
            // 触发 EPIPE → SIGPIPE → 干掉整个 wallpaperengine-cli daemon（连带 Web 壁纸窗口消失）。
            // 即使 daemon 已加 signal(SIGPIPE, SIG_IGN) 兜底，App 这边也保持"半双工读完再关"的礼貌行为，
            // 防止旧版本 daemon 二进制（无 SIGPIPE 防护）的用户升级 App 后继续踩坑。
            var responseBuf = Data(repeating: 0, count: 64)
            _ = responseBuf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, 64, 0) }
        }
    }

    /// 热切换所有在线 Scene（wallpaper-wgpu）与 Web（wallpaperengine-cli）窗口的沉浸层级。
    func setImmersionMode(_ enabled: Bool) {
        isImmersionModeActive = enabled
        if !enabled { WallpaperTimeVariantScheduler.shared.resumePendingSamples() }
        for info in screenProcesses.values where info.process.isRunning {
            if let immersionURL = info.immersionControlURL {
                writeImmersionControl(url: immersionURL, enabled: enabled)
            }
        }
        if activeRenderKind == .web || screenRenderStates.values.contains(where: { $0.renderKind == .web }) {
            sendImmersionToWebDaemon(enabled: enabled, screen: nil)
        }
    }

    private func writeImmersionControl(url: URL, enabled: Bool) {
        let payload: [String: Any] = ["immersion": enabled]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: []) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func sendImmersionToWebDaemon(enabled: Bool, screen: Int?) {
        let msg = WebDaemonImmersionMessage(
            command: "setImmersion",
            enabled: enabled,
            screen: screen,
            expectsResponse: false
        )
        guard let data = try? JSONEncoder().encode(msg) else { return }
        DispatchQueue.global(qos: .userInteractive).async {
            let socketPath = "/tmp/wallpaperengine-cli.sock"
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            strncpy(&addr.sun_path, socketPath, MemoryLayout.size(ofValue: addr.sun_path) - 1)
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var noSigPipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            let size = MemoryLayout<sockaddr_un>.size
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(size)) }
            }
            guard connected == 0 else { return }
            var length = UInt32(data.count)
            let payload = Data(bytes: &length, count: MemoryLayout<UInt32>.size) + data
            _ = payload.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, payload.count, 0) }
            shutdown(fd, SHUT_WR)
        }
    }

    /// Wait for the daemon's existing OK response. A queued fire-and-forget
    /// send is not opacity completion and must not make the Web request succeed.
    private func sendGoOpaqueToWebDaemon(screen: Int?) async -> Bool {
        let msg = WebDaemonControlMessage(command: "goOpaque", screen: screen)
        guard let data = try? JSONEncoder().encode(msg) else { return false }
        return await Task.detached(priority: .utility) {
            let socketPath = "/tmp/wallpaperengine-cli.sock"
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            strncpy(&addr.sun_path, socketPath, MemoryLayout.size(ofValue: addr.sun_path) - 1)
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var noSigPipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            // A full daemon backlog must not block connect forever.
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }
            let size = MemoryLayout<sockaddr_un>.size
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(size)) }
            }
            if connected != 0 {
                guard errno == EINPROGRESS || errno == EAGAIN else { return false }
                var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                guard poll(&event, 1, 2_000) > 0 else { return false }
                var socketError: Int32 = 0
                var errorSize = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &errorSize) == 0,
                      socketError == 0 else { return false }
            }
            guard fcntl(fd, F_SETFL, flags) == 0 else { return false }
            var length = UInt32(data.count)
            let payload = Data(bytes: &length, count: MemoryLayout<UInt32>.size) + data
            let sent = payload.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, payload.count, 0) }
            guard sent == payload.count else { return false }
            var responseBuf = Data(repeating: 0, count: 64)
            let received = responseBuf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, 64, 0) }
            guard received > 0 else { return false }
            return String(data: responseBuf.prefix(received), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) == "OK"
        }.value
    }

    /// 新底图已推送后保留既有采样窗口，再通知 daemon 恢复不透明。
    private func finalizeWebOpacityTransition(
        path: String, targetScreens: [NSScreen], token: UUID,
        crossTypeRequest: WallpaperCrossTypeTransitionCoordinator.RequestToken,
        samplingReady: Bool = false
    ) async throws {
        guard targetScreens.contains(where: { isWebPosterFinalizeCurrent(path: path, targetScreens: [$0],
            token: token, crossTypeRequest: crossTypeRequest) }) else { return }
        if samplingReady {
            try await Task.sleep(nanoseconds: Self.webOpaqueHoldAfterDesktopWrite)
        }
        for screen in targetScreens {
            guard isWebPosterFinalizeCurrent(path: path, targetScreens: [screen],
                token: token, crossTypeRequest: crossTypeRequest),
                  let index = boundWebIndex(for: screen) else { continue }
            _ = await sendGoOpaqueToWebDaemon(screen: index)
        }
    }

    /// URL equality cannot distinguish A-B-A or a new static request still staging.
    /// Every await also belongs to the cross-type owner acquired by this set request.
    private func isWebPosterFinalizeCurrent(
        path: String, targetScreens: [NSScreen], token: UUID,
        crossTypeRequest: WallpaperCrossTypeTransitionCoordinator.RequestToken
    ) -> Bool {
        let screenIDs = Set(targetScreens.map(\.wallpaperScreenIdentifier))
        guard !isTerminating, !Task.isCancelled, !screenIDs.isEmpty,
              targetScreens.allSatisfy({ target in NSScreen.screens.contains {
                  $0.wallpaperScreenIdentifier == target.wallpaperScreenIdentifier &&
                  $0.wallpaperScreenFingerprint == target.wallpaperScreenFingerprint
              } }),
              isCurrentWebWallpaper(path: path, on: screenIDs) else { return false }
        return screenIDs.allSatisfy {
            webPosterFinalizeTokens[$0] == token
                && WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(crossTypeRequest, screenID: $0)
        }
    }

    /// 该屏当前是否由 Web daemon 渲染。LocalWallpaperApplyService 据此把系统桌面
    /// 写入交给 Web 收尾链（避免两条路一秒内连写同一屏被系统合并丢弃）。
    func isWebRendering(on screen: NSScreen) -> Bool {
        if BackgroundRuntimeRole.isRemoteUI { return false }
        return renderState(for: screen)?.renderKind == .web
    }

    /// 通过 Unix Socket 把 WE 128-frame 频谱 fire-and-forget 推给 daemon。    /// 不读响应、不阻塞：daemon 端 `.audioData` 路由明确不写响应（避免 30fps × OK 塞爆 socket）。
    /// 协议帧格式：[UInt32 length, host byte order][JSON body]，与现有命令保持一致。
    func sendAudioDataToWebDaemon(_ spectrum128: [Float]) {
        guard isCurrentWallpaperWeb else { return }
        guard spectrum128.count == 128 else { return }
        let msg = WebDaemonAudioDataMessage(command: "audioData", spectrum: spectrum128)
        guard let data = try? JSONEncoder().encode(msg) else { return }
        sendFireAndForgetToWebDaemon(data)
    }

    /// 推送系统 Now Playing 到 daemon Web Media Integration。
    func sendMediaUpdateToWebDaemon(
        enabled: Bool,
        title: String,
        artist: String,
        albumTitle: String,
        state: Int,
        position: Double,
        duration: Double,
        rate: Double
    ) {
        guard isCurrentWallpaperWeb || mediaRelayActiveForCurrentWallpaper else { return }
        let msg = WebDaemonMediaUpdateMessage(
            command: "mediaUpdate",
            enabled: enabled,
            title: title,
            artist: artist,
            albumTitle: albumTitle,
            state: state,
            position: position,
            duration: duration,
            rate: rate
        )
        guard let data = try? JSONEncoder().encode(msg) else { return }
        sendFireAndForgetToWebDaemon(data)
    }

    /// 推送封面 data URL（或空字符串清空）。
    func sendMediaThumbnailToWebDaemon(dataURL: String) {
        guard isCurrentWallpaperWeb || mediaRelayActiveForCurrentWallpaper else { return }
        let msg = WebDaemonMediaThumbnailMessage(command: "mediaThumbnail", thumbnail: dataURL)
        guard let data = try? JSONEncoder().encode(msg) else { return }
        sendFireAndForgetToWebDaemon(data)
    }

    /// 推送整首歌词（或 hasLyrics=false 清空）。Web 无 token。
    func sendMediaLyricsToWebDaemon(
        hasLyrics: Bool,
        title: String,
        artist: String,
        songId: String,
        storefront: String,
        source: String,
        lines: [(start: Double, end: Double?, text: String)]
    ) {
        guard isCurrentWallpaperWeb || mediaRelayActiveForCurrentWallpaper else { return }
        let msg = WebDaemonMediaLyricsMessage(
            command: "mediaLyrics",
            hasLyrics: hasLyrics,
            title: title,
            artist: artist,
            songId: songId,
            storefront: storefront,
            source: source,
            lineCount: lines.count,
            lines: lines.map { WebDaemonLyricLine(start: $0.start, end: $0.end, text: $0.text) }
        )
        guard let data = try? JSONEncoder().encode(msg) else { return }
        sendFireAndForgetToWebDaemon(data)
    }

    /// 推送当前歌词行。
    func sendMediaLyricsLineToWebDaemon(
        index: Int,
        text: String,
        nextText: String,
        previousText: String,
        start: Double,
        end: Double?,
        progress: Double,
        elapsedTime: Double,
        hasLine: Bool
    ) {
        guard isCurrentWallpaperWeb || mediaRelayActiveForCurrentWallpaper else { return }
        let msg = WebDaemonMediaLyricsLineMessage(
            command: "mediaLyricsLine",
            index: index,
            text: text,
            nextText: nextText,
            previousText: previousText,
            start: start,
            end: end,
            progress: progress,
            elapsedTime: elapsedTime,
            hasLine: hasLine
        )
        guard let data = try? JSONEncoder().encode(msg) else { return }
        sendFireAndForgetToWebDaemon(data)
    }

    /// 通用 fire-and-forget Unix socket 发送（audio / media 共用）。
    private func sendFireAndForgetToWebDaemon(_ data: Data, on queue: DispatchQueue? = nil) {
        let socketPath = "/tmp/wallpaperengine-cli.sock"
        (queue ?? DispatchQueue.global(qos: .userInitiated)).async {
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            strncpy(&addr.sun_path, socketPath, MemoryLayout.size(ofValue: addr.sun_path) - 1)

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return }
            defer { close(fd) }

            let size = MemoryLayout<sockaddr_un>.size
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(size))
                }
            }
            guard connected == 0 else { return }

            var length = UInt32(data.count)
            let payload = Data(bytes: &length, count: MemoryLayout<UInt32>.size) + data
            _ = payload.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, payload.count, 0) }
            // 不 recv：daemon 对 audio/media 不发响应；shutdown 让对端 EOF，defer 会关闭本端 fd。
            shutdown(fd, SHUT_WR)
        }
    }

    /// 拖拽期间的高频 Web crop 更新：daemon 不响应，避免 30fps 下 socket 读写堆积。
    private func sendWebCropToWebDaemon(for screen: NSScreen) {
        guard let data = webCropMessageData(for: screen, expectsResponse: false) else { return }
        sendFireAndForgetToWebDaemon(data, on: webCropSendQueue)
    }

    private func webCropMessageData(for screen: NSScreen, expectsResponse: Bool) -> Data? {
        guard let target = nextWebCropParameters(for: screen) else { return nil }
        let message = WebDaemonCropMessage(
            command: "crop",
            crop: target.parameters.crop,
            viewport: target.parameters.viewport,
            letterboxColorHex: target.parameters.letterboxColorHex,
            cropRevision: target.parameters.cropRevision,
            cropTiled: target.parameters.cropTiled,
            screen: target.screenIndex,
            expectsResponse: expectsResponse
        )
        return try? JSONEncoder().encode(message)
    }

    private func nextWebCropParameters(for screen: NSScreen, installingAt index: Int? = nil) -> (screenIndex: Int, parameters: WebCropParameters)? {
        guard let screenIndex = index ?? boundWebIndex(for: screen) else { return nil }
        let revision = (webCropRevisionByScreenIndex[screenIndex] ?? 0) &+ 1
        webCropRevisionByScreenIndex[screenIndex] = revision

        let settings = DisplayCropSettingsStore.shared.settings(for: screen)
        // Web crop transforms the entire HTML document, whose logical canvas is
        // the screen-sized WebView. Media/canvas intrinsic sizes must not affect it.
        let wallpaperSize = screen.frame.size
        let layout = CropLayoutEngine.compute(
            wallpaperSize: wallpaperSize,
            screenSize: screen.frame.size,
            settings: settings
        )
        let shouldApplyCrop = settings.shouldApplyCrop
        let viewport = layout.viewportRect
        let isFullViewport = abs(viewport.x) < 0.0001 && abs(viewport.y) < 0.0001
            && abs(viewport.w - 1) < 0.0001 && abs(viewport.h - 1) < 0.0001
        let parameters = WebCropParameters(
            crop: shouldApplyCrop
                ? [layout.wallpaperCropRect.x, layout.wallpaperCropRect.y, layout.wallpaperCropRect.w, layout.wallpaperCropRect.h]
                : nil,
            viewport: shouldApplyCrop && (!isFullViewport || layout.isTiled)
                ? [viewport.x, viewport.y, viewport.w, viewport.h]
                : nil,
            letterboxColorHex: settings.letterboxColorHex,
            cropRevision: revision,
            cropTiled: layout.isTiled
        )
        if revision <= 3 || revision % 15 == 0 {
            let cropDescription = parameters.crop?.map { String(format: "%.4f", $0) }.joined(separator: ",") ?? "nil"
            AppLogger.debug(.wallpaper, "Web crop enqueue", metadata: [
                "screenID": screen.wallpaperScreenIdentifier,
                "screenIndex": screenIndex,
                "revision": revision,
                "pan": String(format: "%.4f,%.4f", settings.pan.x, settings.pan.y),
                "zoom": String(format: "%.4f", settings.zoom),
                "wallpaperSize": String(format: "%.0fx%.0f", wallpaperSize.width, wallpaperSize.height),
                "screenSize": String(format: "%.0fx%.0f", screen.frame.width, screen.frame.height),
                "crop": cropDescription
            ])
        }
        return (screenIndex, parameters)
    }

    /// 解析 WE project.json 判断是否需要实时音频频谱。
    /// 命中规则任一为真：`audio.enabled == true` 或 `general.supportsaudioprocessing == true`。
    /// JSON 损坏 / 字段缺失 / 类型错误 → false（不抛）。
    static func wallpaperRequiresAudio(projectJSONURL: URL) -> Bool {
        guard let data = try? Data(contentsOf: projectJSONURL) else { return false }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        if let audio = obj["audio"] as? [String: Any],
           let enabled = audio["enabled"] as? Bool, enabled {
            return true
        }
        if let general = obj["general"] as? [String: Any],
           let supports = general["supportsaudioprocessing"] as? Bool, supports {
            return true
        }
        return false
    }

    /// project.json `type` 是否为 Web（大小写不敏感）
    static func wallpaperIsWebType(projectJSONURL: URL) -> Bool {
        guard let data = try? Data(contentsOf: projectJSONURL) else { return false }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        guard let type = obj["type"] as? String else { return false }
        return type.lowercased() == "web"
    }

    /// 单点真相：扫描所有屏幕当前 web 壁纸的 project.json，
    /// 只要有任意一块屏正在跑需要音频的 web 壁纸，就启 audio relay；
    /// 只要有任意一块在线 web 壁纸，就启 media relay（Media Integration）。
    /// 任何会改变 `screenRenderStates` 或新增/停止 web 渲染的路径都应该在尾部调用一次。
    func ensureAudioRelayMatchesActiveWallpaper(projectRoot: String? = nil) {
        guard BackgroundRuntimeRole.isHelper else { return }

        var needsAudio = false
        var needsMedia = false
        // 只扫描当前在线屏上的 web 壁纸；断线保留的 orphan state 不得继续占用中继
        let onlineIDs = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier))
        let onlineFingerprints = Set(NSScreen.screens.map(\.wallpaperScreenFingerprint))
        for state in screenRenderStates.values where state.renderKind == .web {
            let stillOnline = onlineIDs.contains(state.screenID)
                || onlineFingerprints.contains(state.screenFingerprint)
            guard stillOnline else { continue }
            needsMedia = true
            let projectJSON = URL(fileURLWithPath: state.path).appendingPathComponent("project.json")
            if Self.wallpaperRequiresAudio(projectJSONURL: projectJSON) {
                needsAudio = true
            }
            if needsAudio && needsMedia { break }
        }
        // 兜底：调用方明确传入的 projectRoot（刚 setWebWallpaper 完，可能 recordRenderState 还未到）
        // 仅当 project.json type=Web 时才计入，避免 scene 路径误启 media relay
        if let projectRoot {
            let projectJSON = URL(fileURLWithPath: projectRoot).appendingPathComponent("project.json")
            if Self.wallpaperIsWebType(projectJSONURL: projectJSON) {
                needsMedia = true
                if !needsAudio, Self.wallpaperRequiresAudio(projectJSONURL: projectJSON) {
                    needsAudio = true
                }
            }
        }

        // 息屏/全局暂停时 WebView 不需要系统音频捕获与媒体轮询。
        if isExternalPaused || (isDisplayAsleep
            && DynamicWallpaperAutoPauseManager.shared.displaySleepPolicy == .pause) {
            needsAudio = false
            needsMedia = false
        }

        if needsAudio && !audioRelayActiveForCurrentWallpaper {
            WallpaperWebAudioRelay.shared.start()
            audioRelayActiveForCurrentWallpaper = true
        } else if !needsAudio && audioRelayActiveForCurrentWallpaper {
            WallpaperWebAudioRelay.shared.stop()
            audioRelayActiveForCurrentWallpaper = false
        }

        // 先置标志再 start：start() 内会立刻 force 推一帧，需放行 sendMedia*
        if needsMedia && !mediaRelayActiveForCurrentWallpaper {
            mediaRelayActiveForCurrentWallpaper = true
            WallpaperWebMediaRelay.shared.start()
        } else if !needsMedia && mediaRelayActiveForCurrentWallpaper {
            WallpaperWebMediaRelay.shared.stop()
            mediaRelayActiveForCurrentWallpaper = false
        } else if needsMedia && mediaRelayActiveForCurrentWallpaper {
            // 换了一张 web 壁纸：强制重推，避免新页错过首帧
            WallpaperWebMediaRelay.shared.forcePush()
        }
    }

    /// 任何"完全停止外部引擎/暂停"的路径必须调用，确保 relay 不残留 SCK。
    func stopAudioRelayIfActive() {
        guard BackgroundRuntimeRole.isHelper else { return }

        guard audioRelayActiveForCurrentWallpaper else { return }
        WallpaperWebAudioRelay.shared.stop()
        audioRelayActiveForCurrentWallpaper = false
    }

    func stopMediaRelayIfActive() {
        guard BackgroundRuntimeRole.isHelper else { return }

        guard mediaRelayActiveForCurrentWallpaper else { return }
        WallpaperWebMediaRelay.shared.stop()
        mediaRelayActiveForCurrentWallpaper = false
    }

    /// 切换暂停/恢复
    func toggleWallpaper() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("engine.toggle", [:]); return }

        guard isControllingExternalEngine else {
            print("[WallpaperEngineXBridge] toggleWallpaper: 跳过，当前未控制外部引擎")
            return
        }
        let currentState = isExternalPaused ? "已暂停" : "运行中"
        print("[WallpaperEngineXBridge] toggleWallpaper: 切换渲染状态 (当前=\(currentState))")
        if isExternalPaused {
            resumeWallpaper()
        } else {
            pauseWallpaper()
        }
    }

    /// 停止渲染（终止进程）
    func stopWallpaper() {
        if BackgroundRuntimeRole.isIsolatedTest { return }
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("engine.stop", [:]); return }

        releaseSceneHandoff(
            screenIDs: Array(Set(sceneOwnership.generations.keys).union(NSScreen.screens.map(\.wallpaperScreenIdentifier))),
            reason: "stopWallpaper"
        )
        print("[WallpaperEngineXBridge] stopWallpaper: 停止所有实时渲染 (进程数=\(screenProcesses.count))")
        ensureStoppedForNonCLIWallpaper()
    }

    /// 用户从状态栏关闭动态壁纸时调用：停止当前 renderer，但保留持久化状态，方便再次点击开启恢复。
    func disableWallpaperKeepingRestoreState() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("engine.disable", [:]); return }

        cancelWakeRecovery()
        print("[WallpaperEngineXBridge] disableWallpaperKeepingRestoreState: 关闭渲染并保留恢复状态 (进程数=\(screenProcesses.count))")
        // 对称关闭静态图 overlay（保持久化，与保留 WE 恢复状态语义一致）
        StaticImageWallpaperOverlayManager.shared.hideAll()
        let statesToRestore = Array(screenRenderStates.values)
        stopRenderProcess()
        Task { try? await Self.runLegacyCLIClientCommand(["stop"]) }
        stopAudioRelayIfActive()
        stopMediaRelayIfActive()
        isControllingExternalEngine = false
        isExternalPaused = false
        perScreenPausedScreenIDs.removeAll()
        displaySleepPausedScreenIDs.removeAll()
        closeRendererLogs()
        screenProcesses.removeAll()
        _deinitPIDs.removeAll()
        targetScreenIDs.removeAll()
        targetScreenFingerprints.removeAll()
        webSlots = WebWallpaperSlots()
        screenRenderStates.removeAll()
        lastAppliedScreenConfigurations.removeAll()
        preserveRestoreState(statesToRestore)
    }

    /// 切换为**非** wallpaper-wgpu 壁纸时必须调用
    func ensureStoppedForNonCLIWallpaper() {
        if BackgroundRuntimeRole.isIsolatedTest { return }
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("engine.ensureStopped", [:]); return }
        cancelWakeRecovery()
        releaseSceneHandoff(
            screenIDs: Array(Set(sceneOwnership.generations.keys).union(NSScreen.screens.map(\.wallpaperScreenIdentifier))),
            reason: "ensureStoppedForNonCLIWallpaper"
        )

        let processCount = screenProcesses.count
        AppLogger.error(.wallpaper, "ensureStoppedForNonCLIWallpaper(全局)", metadata: ["processCount": processCount])
        print("[WallpaperEngineXBridge] ensureStoppedForNonCLIWallpaper: 开始清理 \(processCount) 个渲染进程")
        terminateUntrackedDesktopRenderers(reason: "ensureStoppedGlobal")
        if #available(macOS 26.0, *) {
            LockScreenWallpaperService.shared.clearRealtimeSourceIfNeeded()
        }
        stopRenderProcess()
        // 同步杀掉旧 CLI daemon（fire-and-forget 的 client 命令在 App 退出场景来不及发出，
        // 且 stop client 自己还会再 fork daemon — 直接按 PID kill 最稳妥）
        Task { await Self.killLegacyDaemonIfRunning(waitForExit: false) }
        activeRenderKind = nil
        stopAudioRelayIfActive()
        stopMediaRelayIfActive()
        isControllingExternalEngine = false
        isExternalPaused = false
        perScreenPausedScreenIDs.removeAll()
        displaySleepPausedScreenIDs.removeAll()
        closeRendererLogs()
        screenProcesses.removeAll()
        _deinitPIDs.removeAll()
        targetScreenIDs.removeAll()
        targetScreenFingerprints.removeAll()
        lastAppliedScreenConfigurations.removeAll()
        WaifuXPreferences.shared.removeObject(forKey: controllingExternalKey)
        WaifuXPreferences.shared.removeObject(forKey: targetScreenIDsKey)
        WaifuXPreferences.shared.removeObject(forKey: targetScreenFingerprintsKey)
        WaifuXPreferences.shared.removeObject(forKey: screenRenderStatesKey)
        webSlots = WebWallpaperSlots()
        screenRenderStates.removeAll()
        print("[WallpaperEngineXBridge] ensureStoppedForNonCLIWallpaper: 清理完成")
    }

    /// 切换指定屏幕为非 wallpaper-wgpu 壁纸时调用，避免误杀其他屏幕的实时渲染。
    func ensureStoppedForNonCLIWallpaper(for targetScreen: NSScreen?) {
        if BackgroundRuntimeRole.isIsolatedTest { return }
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("engine.ensureScreenStopped", ["screen": targetScreen]); return }

        guard let targetScreen else {
            AppLogger.error(.wallpaper, "ensureStoppedForNonCLIWallpaper(for:): targetScreen 为 nil，转为全量清理")
            ensureStoppedForNonCLIWallpaper()
            return
        }

        invalidateWakeRecovery(on: [targetScreen])
        let screenID = targetScreen.wallpaperScreenIdentifier
        terminateUntrackedDesktopRenderers(
            targetScreenIDs: Set([screenID]),
            reason: "ensureStoppedForScreen"
        )
        guard isManaging(screen: targetScreen) else {
            AppLogger.error(.wallpaper, "ensureStoppedForNonCLIWallpaper(for:): 屏幕不受外部引擎管理，跳过", metadata: ["screenID": screenID])
            return
        }
        AppLogger.error(.wallpaper, "ensureStoppedForNonCLIWallpaper(for:)", metadata: ["screenID": screenID, "screenProcesses": screenProcesses.count])

        if #available(macOS 26.0, *) {
            LockScreenWallpaperService.shared.clearRealtimeSourceIfNeeded()
        }
        let targetState = renderState(for: targetScreen)
        if targetState?.renderKind == .web || (targetState == nil && activeRenderKind == .web) {
            stopWebSlot(for: screenID)
        }

        if let info = screenProcesses[screenID] {
            screenWatchdogs[info.pid]?.cancel()
            screenWatchdogs.removeValue(forKey: info.pid)
            // 先终止 afplay 音频子进程（SIGTERM handler 可能来不及执行）
            killAllAudioChildren(pid: info.pid)
            terminateRenderer(pid: info.pid)
            let pid = info.pid
            let watchdog = DispatchWorkItem {
                if kill(pid, 0) == 0 {
                    print("[WallpaperEngineXBridge] 目标屏 renderer 未响应 terminate，发送 SIGKILL (pid=\(pid))")
                    kill(pid, SIGKILL)
                }
            }
            screenWatchdogs[pid] = watchdog
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: watchdog)
            removeScreenProcess(screenID)
            _deinitPIDs.remove(pid)
        }

        removeRenderState(for: targetScreen)
        perScreenPausedScreenIDs.remove(screenID)
        displaySleepPausedScreenIDs.remove(screenID)
        updateControlStateFromScreenStates()
        // 这块屏被切走后，全局可能不再有需要音频的 web 壁纸了
        ensureAudioRelayMatchesActiveWallpaper()
        persistState()
    }

    /// 黑场交接专用：Web renderer 必须确认 stop-screen IPC 已完成后才能揭开
    /// 新壁纸。普通同步入口为了兼容旧调用仍是 fire-and-forget；过渡路径不能用它，
    /// 否则黑场退去时旧 WKWebView 仍可能盖在新视频/照片上。
    func ensureStoppedForNonCLIWallpaperForTransition(for targetScreen: NSScreen) async {
        if BackgroundRuntimeRole.isRemoteUI { _ = try? await BackgroundRuntimeBridge.request("engine.ensureTransitionStopped", ["screen": targetScreen]); return }

        invalidateWakeRecovery(on: [targetScreen])
        let screenID = targetScreen.wallpaperScreenIdentifier
        terminateUntrackedDesktopRenderers(
            targetScreenIDs: Set([screenID]),
            reason: "crossTypeTransition"
        )
        // 视频 / 静态图接管该屏：Scene 请求作废，过渡图（含失败回退静态图）收掉。
        releaseSceneHandoff(screenIDs: [screenID], reason: "crossTypeTransition")
        guard isManaging(screen: targetScreen) else {
            // A stale daemon can outlive its host-side render state. If no
            // online Web screen remains, retire that daemon before exposing
            // the replacement static/system desktop.
            await stopLegacyCLIDaemonIfIdle()
            return
        }

        let targetState = renderState(for: targetScreen)
        if targetState?.renderKind == .web || (targetState == nil && activeRenderKind == .web) {
            await stopWebSlot(for: screenID)?.value
        }

        // IPC 已返回后直接清理本地管理状态和可能存在的 Scene 进程。
        // 不再调用同步版本：它会再次异步发送 stop-screen，最后一块 Web 屏退出时
        // 甚至可能重新拉起 daemon client，造成旧窗口重新排到新壁纸前面。
        if #available(macOS 26.0, *) {
            LockScreenWallpaperService.shared.clearRealtimeSourceIfNeeded()
        }
        if let info = screenProcesses[screenID] {
            screenWatchdogs[info.pid]?.cancel()
            screenWatchdogs.removeValue(forKey: info.pid)
            killAllAudioChildren(pid: info.pid)
            perScreenPausedScreenIDs.remove(screenID)
            terminateRenderer(pid: info.pid)
            let pid = info.pid
            // Scene 进程可能刚从 SIGSTOP 恢复。黑场必须等它的窗口真正退出，
            // 不能像普通清理那样安排一个 2 秒后的 watchdog 就立刻揭开。
            let gracefulDeadline = Date().addingTimeInterval(0.45)
            while kill(pid, 0) == 0 && Date() < gracefulDeadline {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            if kill(pid, 0) == 0 {
                kill(pid, SIGKILL)
                let killDeadline = Date().addingTimeInterval(0.30)
                while kill(pid, 0) == 0 && Date() < killDeadline {
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
            }
            removeScreenProcess(screenID)
            _deinitPIDs.remove(pid)
        }
        removeRenderState(for: targetScreen)
        perScreenPausedScreenIDs.remove(screenID)
        updateControlStateFromScreenStates()
        ensureAudioRelayMatchesActiveWallpaper()
        persistState()
        await stopLegacyCLIDaemonIfIdle()
    }

    /// Stops the Web daemon only after the final Web screen has been removed.
    /// The daemon is intentionally shared across displays, so a per-screen
    /// `stop-screen` is not enough when static wallpaper takes over the last one.
    private func stopLegacyCLIDaemonIfIdle() async {
        // A concurrent Web set owns the daemon lifecycle; killing it here could
        // race the new `set` client. That flow reaps the old daemon itself.
        guard !screenRenderStates.values.contains(where: { $0.renderKind == .web }),
              !isSettingWallpaper else { return }
        do {
            _ = try await Self.runLegacyCLIClientCommand(["stop"])
        } catch {
            print("[WallpaperEngineXBridge] ⚠️ 停止空闲 Web daemon 失败: \(error.localizedDescription)")
        }
        await Self.killLegacyDaemonIfRunning(waitForExit: true)
    }

    /// 应用退出前调用：立即杀死所有渲染进程，不等待退出，避免阻塞主线程导致 App 卡死。
    func prepareForAppTermination() {
        guard BackgroundRuntimeRole.isHelper else { return }
        isTerminating = true
        cancelWakeRecovery()
        wallpaperSwitchGeneration &+= 1
        bakedStaticUpdateGeneration &+= 1
        for identity in legacyClientProcesses.values { identity.signal(SIGKILL) }
        legacyClientProcesses.removeAll()
        if BackgroundRuntimeRole.isIsolatedTest { return }

        // `stopScreenProcess` 会先移除字典记录，再等待 watchdog。若用户恰好在
        // 这段窗口退出 App，只遍历 screenProcesses 会漏掉仍活着的子进程。
        let discoveredPIDs = Set(Self.discoverDesktopRenderers().map(\.pid))
        let pidsToKill = discoveredPIDs.union(screenProcesses.values.map(\.pid))
        let processCount = pidsToKill.count
        let pids = pidsToKill.map(String.init).joined(separator: ", ")
        print("[WallpaperEngineXBridge] prepareForAppTermination: 应用退出，立即终止 \(processCount) 个渲染进程 pids=[\(pids)]")
        // 直接 SIGKILL 所有屏幕渲染进程，不做 graceful terminate + 等待
        for pid in pidsToKill {
            kill(pid, SIGCONT)
            kill(pid, SIGKILL)
        }
        // 同步杀掉旧 CLI daemon
        Self.killLegacyDaemonSync()
        closeRendererLogs()
        screenProcesses.removeAll()
        _deinitPIDs.removeAll()
        screenWatchdogs.values.forEach { $0.cancel() }
        screenWatchdogs.removeAll()
        stopAudioRelayIfActive()
        stopMediaRelayIfActive()
        isControllingExternalEngine = false
        isExternalPaused = false
        targetScreenIDs.removeAll()
        targetScreenFingerprints.removeAll()
        lastAppliedScreenConfigurations.removeAll()
    }

    /// 同步终止 `/tmp/wallpaperengine-cli.pid` 指向的 daemon 进程（无视 `activeRenderKind`）。
    /// App 退出 / 切换壁纸时使用，避免遗留 daemon 持续渲染 web 壁纸。
    private static func killLegacyDaemonIfRunning(waitForExit: Bool) async {
        let file = URL(fileURLWithPath: "/tmp/wallpaperengine-cli.pid")
        guard let pid = OwnedDaemonPIDFile.readPID(at: file) else { return }
        guard let cli = resolvedLegacyCLIExecutableURL(),
              let identity = OwnedDaemonPIDFile.identity(at: file, expectedExecutables: [cli]) else {
            // A stale file can name a reused PID owned by another application.
            OwnedDaemonPIDFile.remove(at: file, ifPIDMatches: pid)
            return
        }

        print("[WallpaperEngineXBridge] 终止旧 CLI daemon (pid=\(pid)) waitForExit=\(waitForExit)")
        identity.signal(SIGCONT)
        identity.signal(SIGTERM)

        if waitForExit {
            let deadline = Date().addingTimeInterval(1.5)
            while identity.stillMatches() && Date() < deadline {
                try? await Task.sleep(nanoseconds: 50_000_000) // 50ms
            }
            if identity.stillMatches() {
                print("[WallpaperEngineXBridge] daemon 未响应 SIGTERM，改发 SIGKILL")
                identity.signal(SIGKILL)
                let killDeadline = Date().addingTimeInterval(0.5)
                while identity.stillMatches() && Date() < killDeadline {
                    try? await Task.sleep(nanoseconds: 50_000_000) // 50ms
                }
            }
            OwnedDaemonPIDFile.remove(at: file, ifPIDMatches: pid)
        } else {
            // Keep the PID file discoverable until the process has actually
            // stopped, so a full quit during this grace period can still reap it.
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                identity.signal(SIGKILL)
                OwnedDaemonPIDFile.remove(at: file, ifPIDMatches: pid)
            }
        }
    }

    /// App 退出时同步杀死旧 CLI daemon，不等待退出，避免阻塞主线程。
    private static func killLegacyDaemonSync() {
        let file = URL(fileURLWithPath: "/tmp/wallpaperengine-cli.pid")
        guard let pid = OwnedDaemonPIDFile.readPID(at: file) else { return }
        if let cli = resolvedLegacyCLIExecutableURL(),
           let identity = OwnedDaemonPIDFile.identity(at: file, expectedExecutables: [cli]) {
            identity.signal(SIGKILL)
        }
        OwnedDaemonPIDFile.remove(at: file, ifPIDMatches: pid)
    }

    /// Scene renderer writes canvas-size after the current project has initialized.
    /// WindowServer does not reliably expose backing-store metadata for desktop-level
    /// windows, so readiness must not depend on CGWindowList (that can hold the whole
    /// wallpaper switch busy until timeout). Require the new canvas generation and a
    /// live process to remain stable briefly, then leave several display intervals for
    /// the first drawable before entering the black commit.
    ///
    /// 预算基点是「渲染工作真正开始」的时刻，而不是本函数被调用的时刻：
    /// fresh launch 从渲染进程 spawn 完成（ScreenProcessInfo.sceneBudgetStartedAt）
    /// 起算 —— Helper 冷启动首次解压内嵌 assets 的耗时发生在 spawn 之前，
    /// 不得挤占场景加载预算（2026-10-13 实锤：解压 6s + 重场景加载 9s >
    /// 从 setWallpaper 起算的 10s 死线 → 超时误杀刚完成加载的 renderer，
    /// 第二次尝试因 assets 已缓存而秒成功）。热切换没有进程启动边界，
    /// 预算从进入本函数起算。
    private func waitForScenePresentationReady(
        path: String,
        screens: [NSScreen],
        generation: UInt64,
        freshLaunchBudgetStarts: [String: Date] = [:]
    ) async throws {
        let expectedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        // 12s：重场景（600 粒子 + 4K ASTC 纹理）实测 8~9s，留出余量；
        // 真正卡死的 renderer 仍会被这个死线回收，不会泄漏进程。
        let sceneLoadBudget: TimeInterval = 12
        // 有 fresh launch 屏时死线锚定最早的进程 spawn 时刻；
        // 纯热切换时锚定进入本函数的时刻。
        let budgetAnchor = freshLaunchBudgetStarts.values.min() ?? Date()
        let deadline = budgetAnchor.addingTimeInterval(sceneLoadBudget)
        var stableSince: Date?
        while Date() < deadline {
            guard wallpaperSwitchGeneration == generation else {
                throw WallpaperEngineError.executionFailed("Scene 交接已被更新请求作废")
            }
            let liveScreens = Self.uniqueLiveScreens(preferred: screens)
            guard liveScreens.count == screens.count else {
                throw WallpaperEngineError.executionFailed("Scene 交接目标显示器已变化")
            }
            let allReady = liveScreens.allSatisfy { screen in
                let screenID = screen.wallpaperScreenIdentifier
                guard let state = screenRenderStates[screenID],
                      URL(fileURLWithPath: state.path).standardizedFileURL.path == expectedPath,
                      let process = screenProcesses[screenID],
                      process.process.isRunning,
                      let canvasURL = process.canvasSizeURL else { return false }
                return readCanvasSize(url: canvasURL) != nil
            }
            if allReady {
                if stableSince == nil {
                    stableSince = Date()
                } else if Date().timeIntervalSince(stableSince!) >= 0.24 {
                    // The old video remains in front during this settle period.
                    try? await Task.sleep(nanoseconds: 160_000_000)
                    return
                }
            } else {
                stableSince = nil
            }
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        throw WallpaperEngineError.executionFailed("Scene 实时渲染首帧准备超时，已保留原视频壁纸")
    }

    /// Web 没有 wallpaper-wgpu 的 canvas-size 文件；capture IPC 是 daemon
    /// 真正把 WKWebView 当前 drawable 交给 WindowServer 的边界。连续两次
    /// 有效截图才允许提交，避免 set 命令返回后仍处于空白/加载页。
    private func waitForWebPresentationReady(
        path: String,
        screens: [NSScreen],
        crossTypeRequest: WallpaperCrossTypeTransitionCoordinator.RequestToken,
    ) async throws {
        let expectedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let deadline = Date().addingTimeInterval(12)
        var stablePasses = 0
        while Date() < deadline {
            guard !Task.isCancelled,
                  WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(crossTypeRequest) else {
                throw CancellationError()
            }
            let liveScreens = Self.uniqueLiveScreens(preferred: screens)
            guard liveScreens.count == screens.count else {
                throw WallpaperEngineError.executionFailed("Web 交接目标显示器已变化")
            }

            var allReady = true
            for screen in liveScreens {
                let screenID = screen.wallpaperScreenIdentifier
                guard screenRenderStates[screenID]?.renderKind == .web,
                      URL(fileURLWithPath: screenRenderStates[screenID]?.path ?? "")
                        .standardizedFileURL.path == expectedPath,
                      let screenIndex = boundWebIndex(for: screen) else {
                    allReady = false
                    break
                }
                let captureURL = URL(fileURLWithPath: legacyCLICapturePath(for: screenIndex))
                try? FileManager.default.removeItem(at: captureURL)
                let status = (try? await Self.runLegacyCLIClientCommand(["capture", String(screenIndex)], timeoutSeconds: 3)) ?? -1
                guard !Task.isCancelled,
                      WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(crossTypeRequest) else {
                    throw CancellationError()
                }
                guard status == 0,
                      let source = CGImageSourceCreateWithURL(captureURL as CFURL, nil),
                      CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else {
                    allReady = false
                    break
                }
            }
            if allReady {
                stablePasses += 1
                if stablePasses >= 2 {
                    return
                }
            } else {
                stablePasses = 0
            }
            try await Task.sleep(nanoseconds: 120_000_000)
        }
        throw WallpaperEngineError.executionFailed("Web 实时渲染首帧准备超时，已保留原视频壁纸")
    }

    private func discardPreparedRenderer(on screens: [NSScreen]) async {
        for screen in Self.uniqueLiveScreens(preferred: screens) {
            await ensureStoppedForNonCLIWallpaperForTransition(for: screen)
        }
    }

    private func commitPreparedRendererOverNativeVideo(
        on screens: [NSScreen],
        requestToken: WallpaperCrossTypeTransitionCoordinator.RequestToken? = nil
    ) async {
        await WallpaperCrossTypeTransitionCoordinator.shared.commitPreparedContent(
            on: screens,
            requestToken: requestToken,
            snapshotFallback: { screen in
                guard let posterURL = VideoWallpaperManager.shared.posterURL(for: screen),
                      posterURL.isFileURL,
                      FileManager.default.fileExists(atPath: posterURL.path) else {
                    return nil
                }
                return NSImage(contentsOf: posterURL)
            }
        ) {
            for screen in screens {
                if let requestToken,
                   !WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(requestToken, on: screen) { continue }
                if let requestToken,
                   !WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(requestToken, on: screen) { continue }
                VideoWallpaperManager.shared.stopNativeVideoWallpaperOnly(for: screen)
                StaticImageWallpaperOverlayManager.shared.clearState(for: screen)
            }
        }
    }

    private func setWebWallpaper(
        path: String, targetScreens: [NSScreen]?,
        isCurrent: @escaping @MainActor () -> Bool = { true },
        willSetScreen: @MainActor (NSScreen) -> Void = { _ in }
    ) async throws {
        guard !isTerminating, !Task.isCancelled, isCurrent() else { throw CancellationError() }
        let screens = targetScreens?.isEmpty == false ? targetScreens! : NSScreen.screens
        guard !screens.isEmpty else {
            throw WallpaperEngineError.executionFailed("没有可用的 Web 壁纸目标显示器")
        }

        let ordered = NSScreen.screensOrderedForDisplay
        let targetIndexes = screens.compactMap { screen in
            ordered.firstIndex { $0.wallpaperScreenIdentifier == screen.wallpaperScreenIdentifier }
        }
        guard targetIndexes.count == screens.count else {
            throw WallpaperEngineError.executionFailed("Web 壁纸目标显示器已变化，请重试")
        }

        // wallpaperengine-cli 的 set 命令一次只处理一个屏幕索引。必须逐屏发送，
        // 否则全局多屏轮换会让副屏被记录为已管理、实际却没有 WebView。
        //
        // 此前这条路径只有 print()，而 print 不进 waifux.log —— Web 壁纸失败时
        // 用户侧日志里只剩一条「setWallpaper 开始」和两次 teardown，完全没有
        // 任何可归因的痕迹。这里补齐关键节点（入口 / 每屏结果 / 失败原因）。
        AppLogger.error(.wallpaper, "setWebWallpaper 开始", metadata: [
            "path": path,
            "screens": screens.map(\.wallpaperScreenIdentifier).sorted().joined(separator: ","),
            "targetIndexes": targetIndexes.map(String.init).joined(separator: ",")
        ])
        print("[WallpaperEngineXBridge] 使用旧 wallpaperengine-cli 设置 Web 壁纸: \(path) screenIdx=\(targetIndexes)")
        // 清理旧的 legacy 路径和 per-screen 路径（CLI daemon 写入 per-screen 路径）
        try? FileManager.default.removeItem(atPath: legacyCLIWebCapturePath)
        // 旧版离线 Web 烘焙曾错误写入隐藏 screen=-1 的 PNG；设 Web 时顺手清除遗留。
        try? FileManager.default.removeItem(atPath: legacyCLICapturePath(for: -1))
        for i in 0..<NSScreen.screens.count {
            try? FileManager.default.removeItem(atPath: legacyCLICapturePath(for: i))
        }

        for (screen, index) in zip(screens, targetIndexes) {
            let screenID = screen.wallpaperScreenIdentifier
            guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
            if let previous = webSlots.binding(for: screenID), previous.index != index {
                await stopWebSlot(for: screenID)?.value
            }
            // 等待时主线程可接收其它控制请求，必须等到本槽真正空闲再同步撤销其归属。
            while let pending = pendingWebCommands[index] { await pending.task.value }
            guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
            let live = NSScreen.screensOrderedForDisplay
            guard live.indices.contains(index), live[index].wallpaperScreenIdentifier == screenID,
                  live[index].wallpaperScreenFingerprint == screen.wallpaperScreenFingerprint,
                  let initialCrop = nextWebCropParameters(for: screen, installingAt: index) else {
                pendingWebScreenChange = true
                throw WallpaperEngineError.executionFailed("Web 壁纸目标显示器已变化，请重试")
            }
            guard let cropData = try? JSONEncoder().encode(initialCrop.parameters) else {
                throw WallpaperEngineError.executionFailed("Web 壁纸裁切参数编码失败")
            }
            let configuredFPS = WaifuXPreferences.shared.object(forKey: "wallpaper_engine_fps") as? Double ?? 60
            let safeFPS = configuredFPS.isFinite ? configuredFPS : 60
            let requestedFPS = Int(max(60, min(240, safeFPS)))
            let effectiveFPS = max(60, min(requestedFPS, screen.maxRefreshRate))
            let configuredRenderScale = WaifuXPreferences.shared.object(
                forKey: "web_wallpaper_render_scale_percent"
            ) as? Double ?? 100
            let safeRenderScale = configuredRenderScale.isFinite ? configuredRenderScale : 100
            let renderScalePercent = Int(max(50, min(100, safeRenderScale)))
            let binding = WebWallpaperSlots.Binding(screenID: screenID,
                fingerprint: screen.wallpaperScreenFingerprint, index: index)
            willSetScreen(screen)
            if let displaced = webSlots.beginSet(at: index), displaced.screenID != screenID {
                pendingWebScreenChange = true
            }
            let result = try await Self.runLegacyCLIClientCommandDetailed([
                "set", path, String(initialCrop.screenIndex),
                "--fps", String(effectiveFPS),
                "--render-scale", String(renderScalePercent),
                "--initial-crop", cropData.base64EncodedString()
            ], timeoutSeconds: 12)
            guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
            guard result.status == 0 else {
                let detail = result.output.isEmpty ? "" : ": \(result.output)"
                AppLogger.error(.wallpaper, "setWebWallpaper 单屏失败", metadata: [
                    "path": path,
                    "screenIndex": initialCrop.screenIndex,
                    "exit": result.status,
                    "output": result.output
                ])
                throw WallpaperEngineError.executionFailed(
                    "wallpaperengine-cli set 失败 (screen=\(initialCrop.screenIndex), exit=\(result.status))\(detail)"
                )
            }
            webSlots.installed(binding)
            AppLogger.error(.wallpaper, "setWebWallpaper 单屏完成", metadata: [
                "path": path,
                "screenID": screenID,
                "screenIndex": initialCrop.screenIndex,
                "fps": effectiveFPS,
                "renderScale": renderScalePercent
            ])

        }

        // 初始 crop 已随 `set` 在窗口显示前应用。海报、锁屏和系统静态帧仍保持原始 Web 截图。

        if let propertiesJSON = try? WebWallpaperDesignService.shared.effectivePropertiesJSON(for: path),
           !propertiesJSON.isEmpty {
            for screenIndex in targetIndexes {
                guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
                let status = try await Self.runLegacyCLIClientCommand([
                    "apply-properties",
                    propertiesJSON,
                    String(screenIndex)
                ], timeoutSeconds: 4)
                guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
                if status != 0 {
                    print("[WallpaperEngineXBridge] ⚠️ Web 属性初始化失败 screen=\(screenIndex) exit=\(status)")
                }
            }
        }

        // 初始化 Web 壁纸的音频状态（同步当前 mute/volume）
        let isMuted = VideoWallpaperManager.shared.isMuted
        let volume = VideoWallpaperManager.shared.volume
        for screenIndex in targetIndexes {
            sendAudioControlToWebDaemon(
                muted: isMuted,
                volume: isMuted ? nil : volume,
                screen: screenIndex
            )
        }
    }

    private static func uniqueLiveScreens(preferred: [NSScreen]) -> [NSScreen] {
        let live = NSScreen.screens
        var byID: [String: NSScreen] = [:]
        var byFingerprint: [String: NSScreen] = [:]
        for screen in live {
            byID[screen.wallpaperScreenIdentifier] = screen
            byFingerprint[screen.wallpaperScreenFingerprint] = screen
        }
        var seen = Set<String>()
        return preferred.compactMap { screen in
            let resolved = byID[screen.wallpaperScreenIdentifier]
                ?? byFingerprint[screen.wallpaperScreenFingerprint]
            guard let resolved, seen.insert(resolved.wallpaperScreenIdentifier).inserted else {
                return nil
            }
            return resolved
        }
    }

    /// 海报与锁屏同步是后台附带工作，不参与 Web 壁纸是否设置成功。
    private func scheduleWebPosterCapture(
        path: String, targetScreens: [NSScreen],
        crossTypeRequest: WallpaperCrossTypeTransitionCoordinator.RequestToken
    ) async throws {
        let targetScreens = targetScreens.filter {
            WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(crossTypeRequest, on: $0)
                && isCurrentWebWallpaper(path: path, on: [$0.wallpaperScreenIdentifier])
        }
        guard !targetScreens.isEmpty, !isTerminating, !Task.isCancelled else { return }
        let token = UUID()
        for screen in targetScreens { webPosterFinalizeTokens[screen.wallpaperScreenIdentifier] = token }
        defer {
            for screen in targetScreens where webPosterFinalizeTokens[screen.wallpaperScreenIdentifier] == token {
                webPosterFinalizeTokens.removeValue(forKey: screen.wallpaperScreenIdentifier)
            }
        }
        let contentRoot = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: URL(fileURLWithPath: path))
        let record = webPosterRecord(for: contentRoot)
        let cacheItemID = record?.item.id ?? SceneOfflineBakeService.stableOrphanCacheItemID(contentRootPath: contentRoot.path)
        let bakedVideo = SceneOfflineBakeService.usableArtifact(from: record).map {
            (url: URL(fileURLWithPath: $0.videoPath), itemID: cacheItemID)
        }
        var posterURL = VideoThumbnailCache.shared.cachedSceneBakePosterFileURLIfExists(
            itemID: cacheItemID, forLocalVideo: bakedVideo?.url)
        // 解码与高清采样并行。高清就绪后，即使预览解码较迟也不能降级。
        var previewTask: Task<Void, Never>?
        if posterURL == nil, targetScreens.contains(where: { DesktopWallpaperSyncManager.permitsWrite(to: $0) }) {
            previewTask = Task { @MainActor [weak self] in
                let jpeg = await Task.detached(priority: .userInitiated) {
                    WebDesktopPreview.jpeg(in: contentRoot, candidate: MediaItem.resolveLocalWorkshopPreviewImage(from: contentRoot))
                }.value
                guard let self, let jpeg, !Task.isCancelled else { return }
                let screens = targetScreens.filter {
                    self.isWebPosterFinalizeCurrent(path: path, targetScreens: [$0], token: token, crossTypeRequest: crossTypeRequest)
                        && DesktopWallpaperSyncManager.permitsWrite(to: $0)
                }
                guard !screens.isEmpty else { return }
                let preview = self.desktopSlot(for: path, preview: true, fileExtension: "jpg")
                do {
                    try jpeg.write(to: preview, options: .atomic)
                    _ = self.submitDesktopCover(preview, targetScreens: screens) { [weak self] screen in
                        self?.isWebPosterFinalizeCurrent(path: path, targetScreens: [screen], token: token,
                            crossTypeRequest: crossTypeRequest) == true
                    }
                } catch {
                    AppLogger.warn(.wallpaper, "[WebPoster] 临时预览不可用", metadata: ["error": error.localizedDescription])
                }
            }
        }
        defer { previewTask?.cancel() }
        var samplingReady = false
        do {
            if let bakedVideo {
                posterURL = await ensureSceneBakePosterAndNotify(itemID: bakedVideo.itemID, videoURL: bakedVideo.url) ?? posterURL
            } else if posterURL == nil {
                posterURL = try await captureWebPoster(
                    path: path, contentRoot: contentRoot, cacheItemID: cacheItemID,
                    targetScreens: targetScreens, token: token, crossTypeRequest: crossTypeRequest
                )
            }
            if posterURL != nil { previewTask?.cancel() }
            let targetScreens = targetScreens.filter {
                isWebPosterFinalizeCurrent(path: path, targetScreens: [$0], token: token, crossTypeRequest: crossTypeRequest)
            }
            guard !targetScreens.isEmpty else { return }
            if bakedVideo != nil || posterURL != nil {
                let writtenPosterURL = try await syncWebPosterToStaticTargets(
                    posterURL, path: path, targetScreens: targetScreens, token: token,
                    crossTypeRequest: crossTypeRequest, bakedVideo: bakedVideo,
                    updateLockScreen: bakedVideo == nil
                )
                let extensionSourcePublished: Bool
                if #available(macOS 26.0, *) {
                    extensionSourcePublished = VideoWallpaperManager.shared.isLockScreenEnabled
                        && VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection
                        && !VideoWallpaperManager.shared.isScreenLocked
                } else {
                    extensionSourcePublished = false
                }
                if let writtenPosterURL {
                    samplingReady = await DesktopWallpaperSyncManager.shared.confirmed(writtenPosterURL, on: targetScreens)
                } else {
                    samplingReady = VideoWallpaperManager.shared.isSystemWallpaperSyncEnabled && extensionSourcePublished
                }
            }
        } catch {
            // A failed extension report must not leave the Web layer translucent forever.
            AppLogger.error(.wallpaper, "[WebPoster] 后台同步失败，仍结束透明度", metadata: [
                "error": error.localizedDescription
            ])
            try? await finalizeWebOpacityTransition(
                path: path, targetScreens: targetScreens, token: token,
                crossTypeRequest: crossTypeRequest
            )
            return
        }
        try await finalizeWebOpacityTransition(
            path: path, targetScreens: targetScreens, token: token,
            crossTypeRequest: crossTypeRequest, samplingReady: samplingReady
        )
    }

    /// A finite number of daemon captures; every IPC is separately deadline-bound.
    private func captureWebPoster(
        path: String, contentRoot: URL, cacheItemID: String,
        targetScreens: [NSScreen], token: UUID,
        crossTypeRequest: WallpaperCrossTypeTransitionCoordinator.RequestToken
    ) async throws -> URL? {
        func currentScreens() -> [NSScreen] {
            targetScreens.filter {
                isWebPosterFinalizeCurrent(path: path, targetScreens: [$0], token: token, crossTypeRequest: crossTypeRequest)
            }
        }
        try await Task.sleep(nanoseconds: 7_000_000_000)
        let fileManager = FileManager.default
        let sampleDirectory = fileManager.temporaryDirectory.appendingPathComponent("WaifuX/WebPosterSamples", isDirectory: true)
        let samplePrefix = "web-poster-\(UUID().uuidString)"
        var sampleURLs: [URL] = []
        defer { for url in sampleURLs { try? fileManager.removeItem(at: url) } }
        try fileManager.createDirectory(at: sampleDirectory, withIntermediateDirectories: true)
        var bestCandidate: WebPosterCaptureCandidate?
        for sampleIndex in 0..<4 {
            let screens = currentScreens()
            guard let posterScreen = screens.first(where: { $0 == NSScreen.main }) ?? screens.first,
                  let screenIndex = boundWebIndex(for: posterScreen) else {
                throw CancellationError()
            }
            let captureURL = URL(fileURLWithPath: legacyCLICapturePath(for: screenIndex))
            try? fileManager.removeItem(at: captureURL)
            do {
                let status = try await Self.runLegacyCLIClientCommand(["capture", String(screenIndex)], timeoutSeconds: 3)
                guard isWebPosterFinalizeCurrent(path: path, targetScreens: [posterScreen], token: token,
                    crossTypeRequest: crossTypeRequest), boundWebIndex(for: posterScreen) == screenIndex else { continue }
                if status == 0, fileManager.fileExists(atPath: captureURL.path) {
                    let sampleURL = sampleDirectory.appendingPathComponent("\(samplePrefix)-\(sampleIndex).png")
                    try fileManager.copyItem(at: captureURL, to: sampleURL)
                    sampleURLs.append(sampleURL)
                    if let candidate = await Task.detached(priority: .utility, operation: {
                        Self.webPosterCaptureCandidate(for: sampleURL)
                    }).value, bestCandidate == nil || candidate.score > bestCandidate!.score {
                        bestCandidate = candidate
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                AppLogger.error(.wallpaper, "[WebTransition] Web 海报单次采集失败", metadata: ["error": error.localizedDescription])
            }
            if sampleIndex < 3 { try await Task.sleep(nanoseconds: 1_500_000_000) }
        }
        guard !currentScreens().isEmpty else { throw CancellationError() }
        guard let bestCandidate else { return nil }
        let posterURL = await VideoThumbnailCache.shared.wallpaperEnginePosterJPEGFileURL(
            forImageFile: bestCandidate.url, itemID: cacheItemID, forceRegenerate: true
        )
        guard !currentScreens().isEmpty else { throw CancellationError() }
        if let posterURL, let record = webPosterRecord(for: contentRoot) {
            NotificationCenter.default.post(
                name: .sceneOfflineBakeThumbnailDidUpdate, object: record.item.id, userInfo: ["thumbnailURL": posterURL]
            )
        }
        return posterURL
    }

    /// 对低分辨率副本计算亮度与方差。分数会惩罚几乎纯黑/纯白的片头、闪白和转场帧。
    private nonisolated static func webPosterCaptureCandidate(for url: URL) -> WebPosterCaptureCandidate? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 160,
            kCGImageSourceShouldCacheImmediately: false
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            thumbnailOptions as CFDictionary
        ) else {
            return nil
        }

        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }

        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        let didRender = pixels.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                          | CGBitmapInfo.byteOrder32Big.rawValue
                  ) else {
                return false
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard didRender else { return nil }

        var lumaTotal = 0.0
        var lumaSquaredTotal = 0.0
        let pixelCount = width * height
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let luma = 0.299 * Double(pixels[index])
                + 0.587 * Double(pixels[index + 1])
                + 0.114 * Double(pixels[index + 2])
            lumaTotal += luma
            lumaSquaredTotal += luma * luma
        }

        let meanLuma = lumaTotal / Double(pixelCount)
        let lumaVariance = max(0, lumaSquaredTotal / Double(pixelCount) - meanLuma * meanLuma)
        let contrastScore = min(1, sqrt(lumaVariance) / 56)
        let darknessPenalty = min(1, max(0, (18 - meanLuma) / 18))
        let brightnessPenalty = min(1, max(0, (meanLuma - 242) / 13))
        let score = contrastScore * (1 - darknessPenalty) * (1 - brightnessPenalty)

        return WebPosterCaptureCandidate(
            url: url,
            score: score,
            meanLuma: meanLuma,
            lumaVariance: lumaVariance
        )
    }

    private func webPosterRecord(for contentRoot: URL) -> MediaDownloadRecord? {
        let library = MediaLibraryService.shared
        if let exact = library.downloadRecord(forLocalFilePath: contentRoot.path) {
            return exact
        }
        return library.downloadedItems.first { record in
            record.hasSameLocalContent(as: contentRoot)
                || WorkshopService.resolveWallpaperEngineProjectRoot(
                    startingAt: URL(fileURLWithPath: record.localFilePath)
                ).path == contentRoot.path
        }
    }

    /// Web MP4 烘焙完成时立即复用成片；实时渲染无需重启，锁屏只切换其本地解码源。
    private func syncCompletedWebBakeIfActive(_ artifact: SceneBakeArtifact) {
        guard !isTerminating, isControllingExternalEngine else { return }
        guard let record = MediaLibraryService.shared.downloadedItems.first(where: {
            $0.sceneBakeArtifact?.videoPath == artifact.videoPath
                && $0.sceneBakeArtifact?.renderer == .wallpaperEngineWeb
        }) else {
            return
        }

        let contentRoot = WorkshopService.resolveWallpaperEngineProjectRoot(
            startingAt: URL(fileURLWithPath: record.localFilePath)
        )
        let matchingStates = screenRenderStates.values.filter { state in
            guard state.renderKind == .web else { return false }
            return WorkshopService.resolveWallpaperEngineProjectRoot(
                startingAt: URL(fileURLWithPath: state.path)
            ).path == contentRoot.path
        }
        guard !matchingStates.isEmpty else { return }

        let targetScreenIDs = Set(matchingStates.map(\.screenID))
        let targetScreens = NSScreen.screens.filter {
            targetScreenIDs.contains($0.wallpaperScreenIdentifier)
        }
        guard !targetScreens.isEmpty else { return }

        for screen in targetScreens {
            let id = screen.wallpaperScreenIdentifier
            guard let owner = webCrossTypeRequests[id],
                  WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(owner, screenID: id),
                  let state = screenRenderStates[id] else { continue }
            Task { @MainActor [weak self] in
                do {
                    try await self?.scheduleWebPosterCapture(
                        path: state.path, targetScreens: [screen], crossTypeRequest: owner
                    )
                } catch {
                    AppLogger.error(.wallpaper, "[WebTransition] Web 烘焙同步失败", metadata: ["screenID": id, "error": error.localizedDescription])
                }
            }
        }
    }

    /// 有海报就推给锁屏；有烘焙 MP4 就保持 MP4。任一步失败只结束后台同步。
    @discardableResult
    private func syncWebPosterToStaticTargets(
        _ posterURL: URL?, path: String, targetScreens: [NSScreen], token: UUID,
        crossTypeRequest: WallpaperCrossTypeTransitionCoordinator.RequestToken,
        bakedVideo: (url: URL, itemID: String)?, updateLockScreen: Bool
    ) async throws -> URL? {
        guard isWebPosterFinalizeCurrent(path: path, targetScreens: targetScreens,
            token: token, crossTypeRequest: crossTypeRequest) else { return nil }
        if #available(macOS 26.0, *), VideoWallpaperManager.shared.isLockScreenEnabled,
           VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection,
           !VideoWallpaperManager.shared.isScreenLocked {
            let displayIDs = targetScreens.compactMap {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            }
            let anyExtensionActive = VideoWallpaperManager.shared.isLockScreenExtensionActive
                || displayIDs.contains { WallpaperExtensionSocketServer.shared.hasActivePipeline(for: $0) }
            let readyTimeout: TimeInterval = anyExtensionActive ? 12 : 1.0
            do {
                if let bakedVideo {
                    let ready = await LockScreenWallpaperService.shared.switchActiveInstancesToLocalDecode(
                        videoURL: bakedVideo.url, videoID: bakedVideo.itemID,
                        displayIDs: displayIDs, waitForReady: true, readyTimeout: readyTimeout)
                    guard ready else {
                        throw WallpaperEngineError.executionFailed("壁纸扩展未回报视频换图完成")
                    }
                } else if updateLockScreen, let posterURL {
                    try await LockScreenWallpaperService.shared.cacheStaticImageSource(
                        imageURL: posterURL, displayIDs: displayIDs, waitForReady: true, readyTimeout: readyTimeout)
                }
            } catch {
                AppLogger.error(.wallpaper, "[WebPoster] 锁屏同步失败", metadata: ["error": error.localizedDescription])
                throw error
            }
        }
        guard let posterURL,
              isWebPosterFinalizeCurrent(path: path, targetScreens: targetScreens,
                token: token, crossTypeRequest: crossTypeRequest) else { return nil }
        return applyBakedStaticImage(posterURL, for: path, targetScreens: targetScreens, updateGeneration: nil) { [weak self] screen in
            self?.isWebPosterFinalizeCurrent(path: path, targetScreens: [screen],
                token: token, crossTypeRequest: crossTypeRequest) == true
        }
    }

    private func isCurrentWebWallpaper(path: String, on screenIDs: Set<String>) -> Bool {
        // activeRenderKind is a global preferred kind; another screen may be Scene.
        return !screenIDs.isEmpty && screenIDs.allSatisfy { screenID in
            guard let state = screenRenderStates[screenID] else { return false }
            return state.renderKind == .web && state.path == path
        }
    }

    /// 启动旧 `wallpaperengine-cli` 的客户端子命令（set/pause/resume/stop-screen）。
    /// 这些命令仅作为 IPC 客户端，向 daemon 发完消息就退出；真正的 web 渲染由 daemon 持有。
    @discardableResult
    private static func runLegacyCLIClientCommand(_ arguments: [String], timeoutSeconds: UInt64? = nil) async throws -> Int32 {
        let result = try await runLegacyCLIClientCommandDetailed(arguments, timeoutSeconds: timeoutSeconds)
        return result.status
    }

    /// 同 `runLegacyCLIClientCommand`，额外捕获 stdout/stderr，便于把 daemon ERROR 文案回传给 UI。
    private static func runLegacyCLIClientCommandDetailed(
        _ arguments: [String], timeoutSeconds: UInt64? = nil
    ) async throws -> (status: Int32, output: String) {
        guard !shared.isTerminating, !Task.isCancelled else { throw CancellationError() }
        guard let cli = Self.resolvedLegacyCLIExecutableURL() else {
            print("[WallpaperEngineXBridge] ❌ wallpaperengine-cli 二进制未找到，已搜索所有路径")
            throw WallpaperEngineError.legacyCliNotFound
        }
        let env = legacyCLILaunchEnvironment(for: cli)
        let process = Process()
        process.executableURL = cli
        process.arguments = arguments
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        // Spawn on the same actor as the termination fence. A detached task
        // must not launch a new daemon after quit has finished reaping children.
        try process.run()
        let pid = process.processIdentifier
        let identity = OwnedProcessIdentity.capture(pid)
        if let identity { shared.legacyClientProcesses[pid] = identity }
        // An unresponsive capture IPC cannot keep a staged Web translucent forever.
        // Default nil preserves the semantics of unrelated legacy callers.
        var commandTimedOut = false
        let timeoutTask: Task<Void, Never>? = timeoutSeconds.map { seconds in
            Task { @MainActor in
                do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) }
                catch { return }
                guard process.isRunning else { return }
                commandTimedOut = true
                if let identity { identity.signal(SIGKILL) }
                else { kill(pid, SIGKILL) }
            }
        }
        defer {
            timeoutTask?.cancel()
            shared.legacyClientProcesses.removeValue(forKey: pid)
        }
        let result = await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) { () -> (Int32, String) in
            // Drain before waiting so a full stdout pipe cannot deadlock exit.
            var data = Data()
            while true {
                let chunk = pipe.fileHandleForReading.readData(ofLength: 16 * 1_024)
                if chunk.isEmpty { break }
                let remaining = max(0, 128 * 1_024 - data.count)
                data.append(chunk.prefix(remaining))
            }
            process.waitUntilExit()
            let output = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (process.terminationStatus, output)
            }.value
        } onCancel: {
            identity?.signal(SIGKILL)
        }
        guard !shared.isTerminating, !Task.isCancelled else { throw CancellationError() }
        guard !commandTimedOut else {
            throw WallpaperEngineError.executionFailed("Web IPC 客户端超时（\(arguments.first ?? "command")）")
        }
        return result
    }

    func applyWebWallpaperProperties(_ propertiesJSON: String) async throws {
        if BackgroundRuntimeRole.isRemoteUI { _ = try await BackgroundRuntimeBridge.request("engine.webProperties", ["properties": propertiesJSON]); return }

        guard isCurrentWallpaperWeb else {
            throw WallpaperEngineError.executionFailed("当前没有运行中的 Web 壁纸")
        }

        let targetIndexes = NSScreen.screens.compactMap { screen -> Int? in
            isWebWallpaperOn(screen: screen) ? boundWebIndex(for: screen) : nil
        }
        guard !targetIndexes.isEmpty else {
            throw WallpaperEngineError.executionFailed("当前没有可更新属性的 Web 显示器")
        }

        for screenIndex in targetIndexes {
            let status = try await Self.runLegacyCLIClientCommand([
                "apply-properties",
                propertiesJSON,
                String(screenIndex)
            ])
            guard status == 0 else {
                throw WallpaperEngineError.executionFailed(
                    "Web 壁纸属性热更新失败 (screen=\(screenIndex), exit=\(status))"
                )
            }
        }
    }

    /// 给旧 CLI 客户端进程拼装环境变量（仅 web 壁纸 daemon 使用）。
    private static func legacyCLILaunchEnvironment(for cli: URL) -> [String: String] {
        // 每次拉起/调用 CLI 前刷新控制文件，保证长驻 daemon 读到最新开关
        VideoWallpaperManager.shared.publishSystemWallpaperSyncControlToWebDaemon()
        var env = ProcessInfo.processInfo.environment
        env["LSUIElement"] = "1"
        if #available(macOS 26.0, *) {
            env["WAIFUX_DYNAMIC_LOCK_SCREEN_ENABLED"] = VideoWallpaperManager.shared.isLockScreenEnabled ? "1" : "0"
        } else {
            env["WAIFUX_DYNAMIC_LOCK_SCREEN_ENABLED"] = "0"
        }
        // 与 App 内「系统壁纸同步」一致：关闭时 daemon 不得 setDesktopImageURL
        env["WAIFUX_SYSTEM_WALLPAPER_SYNC_ENABLED"] = VideoWallpaperManager.shared.isSystemWallpaperSyncEnabled ? "1" : "0"
        return env
    }

    /// Xcode 调试器（LLDB/Metal 工具）注入宿主进程的 GPU 调试环境。渲染器子进程
    /// 一旦继承，Metal API 验证层 + GPU 帧捕获会把渲染循环拖到近停摆（实测首秒
    /// 60fps → 29fps、CPU 4.5%，预览窗黑屏）。全部是调试注入，生产无用途，剥离。
    nonisolated static let debugOnlyEnvironmentKeys: [String] = [
        "GPUTOOLS_LOAD_GTMTLCAPTURE",
        "GPUTOOLS_XCODE_DEVELOPER_PATH",
        "MTL_DEBUG_LAYER",
        "MTL_DEBUG_LAYER_VALIDATE_LOAD_ACTIONS",
        "MTL_DEBUG_LAYER_VALIDATE_STORE_ACTIONS",
        "METAL_LOAD_INTERPOSER",
        "METAL_DEVICE_WRAPPER_TYPE",
        "LLVM_PROFILE_FILE",
        "DYLD_INSERT_LIBRARIES",
    ]

    /// 从宿主环境构造渲染子进程环境：**白名单模式**。渲染器只拿到它明确需要的
    /// 变量——Xcode/宿主注入的图形与调试上下文键（GPUTOOLS_*/MTL_*/METAL_*/
    /// CA_*/OBJC_DEBUG 等）种类无法穷举，黑名单已实测漏键（剥离 9 键后 App 内
    /// 渲染仍掉帧）；白名单从根上杜绝继承污染。PATH/DYLD_LIBRARY_PATH 由
    /// rendererLaunchEnvironment 在白名单之后按渲染器路径重建，不继承宿主值。
    /// nonisolated：spawn 点分散在非隔离上下文（bake/预览/web 离线烘焙的后台任务）。
    nonisolated static func sanitizedRendererEnvironment(_ env: [String: String]) -> [String: String] {
        var sanitized: [String: String] = [:]
        for key in rendererEnvironmentAllowKeys {
            if let value = env[key], !value.isEmpty {
                sanitized[key] = value
            }
        }
        return sanitized
    }

    /// 保留随包工具的查找优先级，同时让 afplay 等系统工具可用；不继承宿主 PATH。
    nonisolated static func rendererExecutableSearchPath(directories: [URL]) -> String {
        var seen = Set<String>()
        return (directories.map(\.path) + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"])
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .joined(separator: ":")
    }

    /// 渲染子进程环境白名单：保证进程可运行（用户/临时目录/日志）+ 渲染器自身的
    /// 行为开关（RUST_LOG、模拟音频）。PATH/DYLD_LIBRARY_PATH 不在列——由
    /// rendererLaunchEnvironment 按渲染器所在路径重建，绝不继承宿主值。
    nonisolated static let rendererEnvironmentAllowKeys: [String] = [
        "HOME",
        "USER",
        "LOGNAME",
        "TMPDIR",
        "TEMP",
        "TMP",
        "SHELL",
        "LANG",
        "LC_ALL",
        "RUST_LOG",
        "RUST_BACKTRACE",
        "WE_ENABLE_SIMULATED_AUDIO",
        "WAIFUX_HELPER_TEST_ROOT",
    ]

    private static func rendererLaunchEnvironment(for rendererURL: URL) -> [String: String] {
        let rendererDirectory = rendererURL.deletingLastPathComponent()
        let resourceDirectory = rendererDirectory.lastPathComponent == "Resources"
            ? rendererDirectory
            : rendererDirectory.appendingPathComponent("Resources")
        // 先白名单过滤宿主环境（杜绝 Xcode/宿主图形调试键继承），
        // 再按渲染器所在路径重建 PATH / DYLD_LIBRARY_PATH。
        var environment = sanitizedRendererEnvironment(ProcessInfo.processInfo.environment)

        environment["PATH"] = rendererExecutableSearchPath(directories: [
            rendererDirectory,
            resourceDirectory,
        ])
        environment["DYLD_LIBRARY_PATH"] = [
            rendererDirectory.appendingPathComponent("lib").path,
            resourceDirectory.appendingPathComponent("lib").path,
        ].filter { !$0.isEmpty }.joined(separator: ":")
        environment["LSUIElement"] = "1"
        // 渲染器用 env_logger，默认 info。27.2 上窗口「AppKit 可见、WindowServer 不合成」
        // 的证据在 wallpaper-wgpu 自己的 [windiag] 里，不设这个就只有启动头，没有窗口状态。
        environment["RUST_LOG"] = environment["RUST_LOG"] ?? "info"
        return environment
    }

    private struct RendererLaunch {
        let process: Process
        let logFile: FileHandle?
    }

    private static func rendererLogURL(screenID: String) -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let directory = caches.appendingPathComponent("com.waifux.wallpaperengine/renderer-logs", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let safeID = screenID.map { ch -> Character in
                ch.isLetter || ch.isNumber || ch == "-" || ch == "_" ? ch : "_"
            }
            return directory.appendingPathComponent("screen-\(String(safeID)).log")
        } catch {
            print("[WallpaperEngineXBridge] renderer 日志目录创建失败: \(error.localizedDescription)")
            return nil
        }
    }

    private static func rendererLogFile(screenID: String) -> FileHandle? {
        guard let url = rendererLogURL(screenID: screenID) else { return nil }
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        do {
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 0)
            let header = "=== wallpaper-wgpu screen=\(screenID) \(Date()) ===\n"
            if let data = header.data(using: .utf8) {
                handle.write(data)
            }
            return handle
        } catch {
            print("[WallpaperEngineXBridge] renderer 日志文件打开失败: \(error.localizedDescription)")
            return nil
        }
    }

    private func launchRendererProcess(executableURL: URL, arguments: [String], generation: UInt64, screenID: String) throws -> RendererLaunch {
        guard !isTerminating, !Task.isCancelled else { throw CancellationError() }
        print("[WallpaperEngineXBridge] launchRendererProcess: 启动渲染进程 screen=\(screenID) executable=\(executableURL.lastPathComponent)")
        // 脱敏参数日志：排除 --user-properties 后的长 JSON，避免日志过大
        let safeArgs = arguments.map { arg in
            arg.count > 200 ? String(arg.prefix(100)) + "...(truncated \(arg.count - 200) chars)" : arg
        }
        print("[WallpaperEngineXBridge] launchRendererProcess: 参数 \(safeArgs.joined(separator: " "))")

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = executableURL.deletingLastPathComponent()
        process.environment = Self.rendererLaunchEnvironment(for: executableURL)
        // 渲染器是用户可见的实时渲染进程，必须显式声明 userInteractive。
        //
        // 为什么不能依赖继承：渲染器现在由 Helper（launchd daemon，
        // `spawn type = daemon`）启动，子进程的 `qos_class_main()` 继承该后台上下文
        // = utility。渲染器 `main()` 里的 `pthread_set_qos_class_self_np` 只改主线程
        // （实测主线程 PRI 97），而 dispatch/Metal/音频/V8 等工作线程按
        // `qos_class_main()` 取 QoS，全部停在 PRI 20 被调度器节流。
        // 实测对照（2026-10-27，同二进制同参数同桌面窗口层）：
        //   Helper spawn → measured 19.7/20.2fps，slow 399-582 帧/30s
        //   终端 spawn   → measured 56.6/56.7fps，slow 6 帧/30s
        // 且 `task_policy_set(TASK_BASE_QOS_POLICY/TASK_CATEGORY_POLICY)` 在渲染器内
        // 自提升均返回 rc=0 却无效（工作线程仍 PRI 20）——task QoS class 在 exec 时
        // 确定、事后不可改，只能在 spawn 端声明。
        process.qualityOfService = .userInteractive
        let logFile = Self.rendererLogFile(screenID: screenID)
        process.standardOutput = logFile ?? FileHandle.nullDevice
        process.standardError = logFile ?? FileHandle.nullDevice
        process.terminationHandler = { [weak self] process in
            let event = TerminationEvent(
                pid: process.processIdentifier,
                screenID: screenID,
                generation: generation,
                status: process.terminationStatus,
                reason: process.terminationReason
            )
            self?.enqueueTermination(event)
        }
        do {
            try process.run()
            startRendererMemoryWatchdog(process: process, screenID: screenID)
            print("[WallpaperEngineXBridge] ✅ launchRendererProcess: 渲染进程已启动 screen=\(screenID) pid=\(process.processIdentifier)")
            return RendererLaunch(process: process, logFile: logFile)
        } catch {
            print("[WallpaperEngineXBridge] ❌ launchRendererProcess: 渲染进程启动失败 screen=\(screenID) error=\(error.localizedDescription)")
            print("[WallpaperEngineXBridge] ❌ launchRendererProcess: executableURL=\(executableURL.path) cwd=\(executableURL.deletingLastPathComponent().path)")
            throw error
        }
    }

    /// 实时渲染进程内存看门狗。
    ///
    /// wallpaper-wgpu `--wallpaper` 是长驻全屏 Metal 进程，此前没有任何内存监控
    /// （烘焙/预览子进程各有 1.5GB 看门狗，这里没有），异常场景下会无限膨胀
    /// 拖垮系统。phys_footprint 超限 → 记日志并终止该屏进程；进程退出后由
    /// `processPendingTermination` 照常清理 screenProcesses/renderStates，
    /// 看门狗击杀会进自愈队列重新拉起（同一壁纸持续膨胀时会表现为周期性重启）。
    /// 阈值默认 4096MB，可用 UserDefaults `scene_renderer_memory_limit_mb` 覆盖
    /// （设置 → 壁纸引擎「场景渲染内存上限」）；每轮采样重读，运行中改值 ≤2s 生效。
    /// 启动后 10s 内不采样，避免场景加载期的正常瞬时峰值误杀。
    private func startRendererMemoryWatchdog(process: Process, screenID: String) {
        let pid = process.processIdentifier
        var limitMB = UInt64(Self.resolvedSceneRendererMemoryLimitMB())
        var limitBytes = limitMB * 1_048_576
        let startedAt = Date()
        let graceInterval: TimeInterval = 10
        Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard process.isRunning, process.processIdentifier == pid else { return }
                guard Date().timeIntervalSince(startedAt) >= graceInterval else { continue }
                // 每轮重读阈值：设置页改动无需重启渲染进程即可生效。
                // 偏好对象主线程亲和（类 @MainActor），hop 一次开销可忽略。
                let refreshedLimitMB = UInt64(await MainActor.run { Self.resolvedSceneRendererMemoryLimitMB() })
                if refreshedLimitMB != limitMB {
                    limitMB = refreshedLimitMB
                    limitBytes = limitMB * 1_048_576
                }
                var info = rusage_info_current()
                let status = withUnsafeMutablePointer(to: &info) { pointer in
                    pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                        proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0)
                    }
                }
                guard status == 0 else { continue }
                guard info.ri_phys_footprint > limitBytes else { continue }
                let footprintMB = info.ri_phys_footprint / 1_048_576
                print("[WallpaperEngineXBridge] ⚠️ 渲染进程内存超限 \(footprintMB)MB > \(limitMB)MB，强制终止 (screen=\(screenID) pid=\(pid))")
                AppLogger.error(.wallpaper, "渲染进程内存超限，强制终止", metadata: [
                    "screenID": screenID,
                    "pid": Int(pid),
                    "footprintMB": Int(footprintMB),
                    "limitMB": Int(limitMB)
                ])
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.killAllAudioChildren(pid: pid)
                    self.terminateRenderer(pid: pid, intent: .memoryWatchdog)
                    let workItem = DispatchWorkItem {
                        if kill(pid, 0) == 0 {
                            print("[WallpaperEngineXBridge] 渲染进程未响应内存看门狗 terminate，发送 SIGKILL (pid=\(pid))")
                            kill(pid, SIGKILL)
                        }
                    }
                    self.screenWatchdogs[pid] = workItem
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: workItem)
                }
                return
            }
        }
    }

    /// 看门狗阈值单点解析：默认 4096MB，下限钳 512MB；键值类型不符时回退默认。
    /// 设置页（SettingsViewModel）与云同步导入写的都是 Int，此处 `as? Int` 兼容 NSNumber。
    static func resolvedSceneRendererMemoryLimitMB() -> Int {
        max(512, WaifuXPreferences.shared.object(forKey: "scene_renderer_memory_limit_mb") as? Int ?? 4096)
    }

    private nonisolated func enqueueTermination(_ event: TerminationEvent) {
        os_unfair_lock_lock(terminationLockPtr)
        pendingTerminations[event.pid] = event
        terminationPendingFlag = true
        os_unfair_lock_unlock(terminationLockPtr)
    }

    // MARK: - 进程生命周期管理

    /// 终止渲染进程。
    ///
    /// `intent` 决定这次终止是否算"意外死亡"：只有两条路径都不登记时（崩溃、被外部
    /// kill、Metal surface 死亡），`processPendingTermination` 才会把它排进自愈队列。
    /// 内存看门狗单独走 `.memoryWatchdog`，这样它既能触发自愈，又能在日志里被归因为
    /// 自毁而不是"正常终止"。
    private func terminateRenderer(pid: pid_t, intent: RendererTerminationIntent = .userInitiated) {
        switch intent {
        case .userInitiated:
            intentionallyTerminatedPIDs.insert(pid)
            watchdogTerminatedPIDs.remove(pid)
        case .memoryWatchdog:
            intentionallyTerminatedPIDs.remove(pid)
            watchdogTerminatedPIDs.insert(pid)
        }
        // 主动停止/超限终止说明这一屏在当前意图下不该再跑，顺手清掉可能残留的自愈
        // 记录，否则下一个健康巡检周期会把刚停掉的渲染器又拉起来。
        if let screenID = screenProcesses.first(where: { $0.value.pid == pid })?.key {
            pendingSceneRecoveries.removeValue(forKey: screenID)
        }
        // SIGTERM sent to a SIGSTOP'ed renderer remains pending and its desktop
        // window stays visible. SIGCONT is harmless for a running process and makes
        // termination deterministic for auto-paused Scene wallpapers.
        kill(pid, SIGCONT)
        kill(pid, SIGTERM)
    }

    /// 只识别带 WaifuX wallpaper-control 文件的桌面 Scene 进程，避免误伤
    /// SceneOfflineBake/BakeService 启动的离线渲染任务。
    private nonisolated static func discoverDesktopRenderers() -> [DiscoveredDesktopRenderer] {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,ppid=,command="]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return []
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let output = String(data: data, encoding: .utf8) else { return [] }

        return output.split(separator: "\n").compactMap { line in
            let columns = line.split(
                maxSplits: 2,
                omittingEmptySubsequences: true,
                whereSeparator: { $0 == " " || $0 == "\t" }
            )
            guard columns.count == 3,
                  let pid = pid_t(columns[0]),
                  let parentPID = pid_t(columns[1]),
                  pid > 0 else {
                return nil
            }
            let command = String(columns[2])
            guard command.contains("/wallpaper-wgpu "),
                  command.contains(" --wallpaper-control "),
                  command.contains("waifux-wallpaper-wgpu-wallpaper-") else {
                return nil
            }
            return DiscoveredDesktopRenderer(
                pid: pid,
                parentPID: parentPID,
                command: command
            )
        }
    }

    private static func rendererControlMarker(for screenID: String) -> String {
        let safeID = screenID.map { ch -> Character in
            ch.isLetter || ch.isNumber || ch == "-" || ch == "_" ? ch : "_"
        }
        return "waifux-wallpaper-wgpu-wallpaper-\(String(safeID))-"
    }

    /// 清除不在当前 `screenProcesses` 登记中的桌面 renderer。先 SIGCONT 是为
    /// 了解除自动暂停留下的 SIGSTOP；孤儿没有任何状态需要保存，随后直接
    /// SIGKILL，确保它的窗口在新壁纸揭开前从 WindowServer 消失。
    @discardableResult
    private func terminateUntrackedDesktopRenderers(
        targetScreenIDs: Set<String>? = nil,
        reason: String
    ) -> [pid_t] {
        let managedPIDs = Set(screenProcesses.values.map(\.pid))
        let targetMarkers = targetScreenIDs.map { ids in
            ids.map(Self.rendererControlMarker(for:))
        }
        let candidates = Self.discoverDesktopRenderers().filter { renderer in
            guard !managedPIDs.contains(renderer.pid) else { return false }
            guard let targetMarkers else { return true }
            return targetMarkers.contains { renderer.command.contains($0) }
        }
        guard !candidates.isEmpty else { return [] }

        for renderer in candidates {
            kill(renderer.pid, SIGCONT)
            kill(renderer.pid, SIGTERM)
            if kill(renderer.pid, 0) == 0 {
                kill(renderer.pid, SIGKILL)
            }
        }
        let pids = candidates.map(\.pid)
        AppLogger.error(.wallpaper, "Reaped untracked wallpaper-wgpu desktop renderers", metadata: [
            "reason": reason,
            "pids": pids.map(String.init).joined(separator: ","),
            "parents": candidates.map { "\($0.pid):\($0.parentPID)" }.joined(separator: ","),
            "targets": targetScreenIDs?.sorted().joined(separator: ",") ?? "all"
        ])
        return pids
    }

    /// 终止 wallpaper-wgpu 渲染器启动的 afplay 子进程（音频播放）。
    ///
    /// 切换壁纸时，wallpaper-wgpu 收到 SIGTERM 后会通过 ctrlc handler 调用 `stop_all_owned()` 清理 afplay，
    /// 但 SIGTERM → handler → exit 需要时间；若 watchdog 在 handler 完成前发送 SIGKILL，
    /// afplay 会成为孤儿进程继续播放音频。
    /// 此方法在 SIGTERM 之前主动终止 afplay 子进程，确保音频立即停止。
    private func killAllAudioChildren(pid: pid_t) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        task.arguments = ["-f", "afplay.*wallpaper-wgpu-audio-\(pid)"]
        try? task.run()
        task.waitUntilExit()
    }

    /// 终止所有渲染进程
    private func stopRenderProcess(waitForExit: Bool = false) {
        // 主动停止即用户/系统的明确意图，自愈队列一律作废，避免巡检把刚停掉的拉起来。
        pendingSceneRecoveries.removeAll()
        // 先处理已堆积的终止事件，避免与新进程状态混淆
        processPendingTermination()

        screenChangeRestartWorkItem?.cancel()
        screenChangeRestartWorkItem = nil
        for (_, item) in screenWatchdogs { item.cancel() }
        screenWatchdogs.removeAll()
        activeRenderKind = activeRenderKind == .scene ? nil : activeRenderKind

        let processCount = screenProcesses.count
        guard !screenProcesses.isEmpty else {
            print("[WallpaperEngineXBridge] stopRenderProcess: 无活跃进程，跳过 (waitForExit=\(waitForExit))")
            return
        }
        print("[WallpaperEngineXBridge] stopRenderProcess: 终止 \(processCount) 个渲染进程 (waitForExit=\(waitForExit))")
        // 列出所有要终止的 PID
        let pidList = screenProcesses.values.map { "\($0.pid)(screen=\($0.screenID))" }.joined(separator: ", ")
        print("[WallpaperEngineXBridge] stopRenderProcess: 终止目标 pids=[\(pidList)]")

        // 终止所有屏幕进程（先清理 afplay 子进程，确保音频立即停止）
        for (_, info) in screenProcesses {
            killAllAudioChildren(pid: info.pid)
            terminateRenderer(pid: info.pid)
        }

        if waitForExit {
            let deadline = Date().addingTimeInterval(2.0)
            while !screenProcesses.isEmpty && Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
                processPendingTermination()
            }
            for (_, info) in screenProcesses where kill(info.pid, 0) == 0 {
                print("[WallpaperEngineXBridge] 退出前 renderer 未及时退出，发送 SIGKILL (pid=\(info.pid))")
                kill(info.pid, SIGKILL)
            }
            if !screenProcesses.isEmpty {
                let killDeadline = Date().addingTimeInterval(0.5)
                while !screenProcesses.isEmpty && Date() < killDeadline {
                    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
                    processPendingTermination()
                }
            }
        }

        // 设置 watchdog：2 秒后强制 SIGKILL
        if !waitForExit {
            let currentPIDs = screenProcesses.values.map(\.pid)
            for pid in currentPIDs {
                let watchdog = DispatchWorkItem {
                    if kill(pid, 0) == 0 {
                        print("[WallpaperEngineXBridge] 进程未响应 terminate，发送 SIGKILL (pid=\(pid))")
                        kill(pid, SIGKILL)
                    }
                }
                screenWatchdogs[pid] = watchdog
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: watchdog)
            }
        }

        closeRendererLogs()
        let removedCount = screenProcesses.count
        screenProcesses.removeAll()
        _deinitPIDs.removeAll()
        if activeRenderKind == .scene {
            activeRenderKind = nil
        }
        print("[WallpaperEngineXBridge] stopRenderProcess: 完成清理 (共移除 \(removedCount) 个进程记录)")
    }

    /// 启动新 renderer 前必须确认旧 renderer 已退出，避免“旧进程还在收尾，新进程又被启动”的闪烁和竞态。
    private func stopRenderProcessBeforeLaunch() async {
        processPendingTermination()

        screenChangeRestartWorkItem?.cancel()
        screenChangeRestartWorkItem = nil
        for (_, item) in screenWatchdogs { item.cancel() }
        screenWatchdogs.removeAll()

        let processCount = screenProcesses.count
        guard !screenProcesses.isEmpty else {
            print("[WallpaperEngineXBridge] stopRenderProcessBeforeLaunch: 无旧渲染进程，跳过")
            return
        }
        print("[WallpaperEngineXBridge] stopRenderProcessBeforeLaunch: 启动前清理 \(processCount) 个旧渲染进程")

        // 终止所有屏幕进程（先清理 afplay 子进程，确保音频立即停止）
        for (_, info) in screenProcesses {
            killAllAudioChildren(pid: info.pid)
            terminateRenderer(pid: info.pid)
        }

        let deadline = Date().addingTimeInterval(2.0)
        while !screenProcesses.isEmpty && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
            processPendingTermination()
        }

        // 强制 SIGKILL 剩余进程
        let remaining = screenProcesses
        for (_, info) in remaining where kill(info.pid, 0) == 0 {
            print("[WallpaperEngineXBridge] 旧 renderer 未及时退出，发送 SIGKILL (pid=\(info.pid))")
            kill(info.pid, SIGKILL)
        }
        let killDeadline = Date().addingTimeInterval(0.5)
        while screenProcesses.contains(where: { kill($0.value.pid, 0) == 0 }) && Date() < killDeadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
            processPendingTermination()
        }

        closeRendererLogs()
        screenProcesses.removeAll()
        _deinitPIDs.removeAll()
        processPendingTermination()
    }

    /// 停止指定屏幕的渲染进程（用于 per-screen 更新，不影响其他屏幕）
    private func stopScreenProcess(_ screenID: String) async {
        guard let info = screenProcesses[screenID] else {
            print("[WallpaperEngineXBridge] stopScreenProcess: 屏幕 \(screenID) 无活跃进程，跳过")
            return
        }
        print("[WallpaperEngineXBridge] stopScreenProcess: 停止屏幕 \(screenID) 渲染进程 (pid=\(info.pid))")

        screenWatchdogs[info.pid]?.cancel()
        screenWatchdogs.removeValue(forKey: info.pid)
        // 先终止 afplay 音频子进程（SIGTERM handler 可能来不及执行）
        killAllAudioChildren(pid: info.pid)
        terminateRenderer(pid: info.pid)

        let pid = info.pid
        let watchdog = DispatchWorkItem {
            if kill(pid, 0) == 0 {
                print("[WallpaperEngineXBridge] 目标屏旧 renderer 未及时退出，发送 SIGKILL (pid=\(pid))")
                kill(pid, SIGKILL)
            }
        }
        screenWatchdogs[pid] = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: watchdog)

        // 切换实时壁纸时不等待旧进程自然退出：当前屏幕的状态立即释放，新 renderer 立即启动。
        // 旧进程若还在收尾，由上面的 watchdog 兜底清理。
        removeScreenProcess(screenID)
        screenRenderStates.removeValue(forKey: screenID)
        _deinitPIDs.remove(pid)
        updateControlStateFromScreenStates()
        persistState()
        processPendingTermination()
    }

    /// 读取渲染器日志的最后 N 行，调试异常退出时输出
    private func tailRendererLog(screenID: String, maxLines: Int = 50, maxBytes: Int = 4096) -> String {
        guard let url = Self.rendererLogURL(screenID: screenID),
              FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            return ""
        }
        let totalSize = data.count
        let readOffset = max(0, totalSize - maxBytes)
        let tailData = data.dropFirst(readOffset)
        guard let content = String(data: tailData, encoding: .utf8) else { return "" }
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        let tailLines = lines.suffix(maxLines)
        return tailLines.joined(separator: "\n")
    }

    /// 消费线程安全的进程终止事件（@MainActor 方法，仅供其他 @MainActor 方法调用）
    private func processPendingTermination() {
        let events: [TerminationEvent] = {
            os_unfair_lock_lock(terminationLockPtr)
            defer { os_unfair_lock_unlock(terminationLockPtr) }
            let e = Array(pendingTerminations.values)
            pendingTerminations.removeAll()
            terminationPendingFlag = false
            return e
        }()

        for event in events {
            // 主动停止（切换/退出/断屏/暂停）和内存看门狗自毁都会在发信号前登记 pid，
            // 两者都没命中才说明是崩溃、被外部 kill 或 surface 死亡 —— 这类才进自愈队列。
            let intentionalTermination = intentionallyTerminatedPIDs.remove(event.pid) != nil
            let watchdogTermination = watchdogTerminatedPIDs.remove(event.pid) != nil
            // 先形成退出事实，再检查管理表。stopScreenProcess 会先移除表项，
            // 若先查表 continue，主动停止的 SIGTERM 就永远不会进入 waifux.log。
            let screenEntry = screenProcesses.first(where: { $0.value.pid == event.pid })
            let screenID = screenEntry?.key ?? event.screenID
            var reasonDesc: String
            var isError: Bool
            switch event.reason {
            case .exit:
                if event.status == 0 {
                    reasonDesc = "正常退出 (exit code=0)"
                    isError = false
                } else {
                    reasonDesc = "异常退出 (exit code=\(event.status))"
                    isError = true
                }
            case .uncaughtSignal:
                let sigName = String(cString: Darwin.strsignal(Int32(event.status)))
                if event.status == SIGTERM {
                    reasonDesc = "被正常终止 (signal=SIGTERM/\(event.status): \(sigName))"
                    isError = false
                } else {
                    reasonDesc = "被异常信号终止 (signal=\(event.status): \(sigName))"
                    isError = true
                }
            @unknown default:
                reasonDesc = "未知终止原因 (reason=\(event.reason), status=\(event.status))"
                isError = true
            }
            // 看门狗杀进程是我们自己的决定，但对用户表现为壁纸定格。不在这里改判，
            // SIGTERM 会被当成"正常终止"而完全静默，正是上一轮排障丢掉现场的原因。
            if watchdogTermination {
                reasonDesc += "〔内存看门狗强制终止〕"
                isError = true
            } else if intentionalTermination {
                reasonDesc += "〔主动停止〕"
            }

            let icon = isError ? "❌" : "✅"
            print("[WallpaperEngineXBridge] \(icon) wallpaper-wgpu 进程已退出 屏幕 \(screenID) (pid=\(event.pid), 退出原因: \(reasonDesc))")
            // 全量落 waifux.log：此前正常退出只有 print（error 级导出里完全隐形），
            // 排障时无法区分「没崩」和「崩了没记录」。
            AppLogger.error(.wallpaper, "wallpaper-wgpu 进程已退出", metadata: [
                "screenID": screenID,
                "pid": String(event.pid),
                "reason": reasonDesc,
                "isError": isError ? "1" : "0",
                "expected": intentionalTermination && !watchdogTermination ? "1" : "0",
                "tracked": screenEntry != nil ? "1" : "0"
            ])

            guard let screenEntry else {
                _deinitPIDs.remove(event.pid)
                continue
            }
            try? screenEntry.value.logFile?.close()
            guard event.generation == screenEntry.value.generation else { continue }
            // 交接等待期间保留进程记录与真实退出原因。否则启动崩溃会被错误归类为
            // 4s 控制确认超时；成功交接后仍沿用既有的自愈路径。
            if sceneHandoffInFlightScreenIDs.contains(screenID),
               sceneHandoffSessions[screenID]?.pid == event.pid {
                screenProcesses[screenID]?.handoffTermination = (reasonDesc, isError)
                continue
            }

            // 清理前抓一份状态：意外死亡时它是自愈重建的唯一依据。
            let terminatedScreenState = screenRenderStates[screenID]

            // 异常退出时回读渲染器日志尾部内容，输出到主日志方便排障
            if isError {
                let tail = tailRendererLog(screenID: screenID)
                if !tail.isEmpty {
                    print("[WallpaperEngineXBridge] ════ wallpaper-wgpu 渲染器日志 (尾部) ════")
                    for line in tail.split(separator: "\n") {
                        print("[WallpaperEngineXBridge]   | \(line)")
                    }
                    print("[WallpaperEngineXBridge] ════ 日志结束 ════")
                } else {
                    print("[WallpaperEngineXBridge] ⚠️ wallpaper-wgpu 渲染器日志为空或无法读取")
                }
            }

            removeScreenProcess(screenID)
            screenRenderStates.removeValue(forKey: screenID)
            _deinitPIDs.remove(event.pid)

            // 意外死亡的 scene 屏进自愈队列。主动停止、正在退出 App、web 屏都不排队。
            // 不以 isError 过滤：外部 SIGTERM 会被渲染器捕获后以 exit 0 退出，
            // 它属于 terminateRenderer 文档里的「被外部 kill」，仍需自愈。
            if !intentionalTermination,
               !isTerminating,
               let terminatedScreenState,
               terminatedScreenState.renderKind == .scene {
                enqueueSceneRecovery(
                    screenID: screenID,
                    state: terminatedScreenState,
                    cause: watchdogTermination ? "内存看门狗强制终止" : reasonDesc
                )
            }
        }

        if !events.isEmpty {
            updateControlStateFromScreenStates()
            // ⚠️ 此处不调用 persistState()：终止事件的消费不应擦除 preserveRestoreState
            // 刚刚保存的恢复状态（否则关闭后重新开启时，clearPersistedState 会清空 UserDefaults
            // 中的 restore 数据，导致实时壁纸无法恢复）。所有调用方都已自行处理持久化。
        }
    }

    // MARK: - 状态恢复

    func restoreIfNeeded() async {
        guard BackgroundRuntimeRole.isHelper else { return }

        // 已在控制中（上一个 restore 已完成），跳过避免重复启动
        guard !isControllingExternalEngine else {
            print("[WallpaperEngineXBridge] restoreIfNeeded: 已处于控制状态，跳过")
            return
        }

        if let restoredStates = persistedScreenRenderStates(), !restoredStates.isEmpty {
            for state in restoredStates {
                guard FileManager.default.fileExists(atPath: state.path) else {
                    print("[WallpaperEngineXBridge] 持久化的壁纸路径已不存在，跳过恢复: \(state.path)")
                    continue
                }
                guard let screen = screenForPersistedState(state) else {
                    print("[WallpaperEngineXBridge] 未找到持久化目标显示器，跳过恢复: \(state.screenID)")
                    continue
                }
                let userProps = Self.mergeSceneConfigOverrides(
                    state.userProperties
                        ?? SceneWallpaperPropertiesService.propertiesOverrideJSON(for: state.path),
                    wallpaperPath: state.path
                )
                try? await setWallpaper(path: state.path, targetScreens: [screen], userProperties: userProps)
            }
            if screenRenderStates.isEmpty {
                clearPersistedState()
            }
            return
        }

        if let path = WaifuXPreferences.shared.string(forKey: lastWallpaperPathKey) {
            lastWallpaperPath = path
        }
        targetScreenIDs = Set(WaifuXPreferences.shared.stringArray(forKey: targetScreenIDsKey) ?? [])
        targetScreenFingerprints = Set(WaifuXPreferences.shared.stringArray(forKey: targetScreenFingerprintsKey) ?? [])

        guard WaifuXPreferences.shared.bool(forKey: controllingExternalKey) else { return }
        guard let path = lastWallpaperPath else { return }

        // ✅ 检查路径是否存在，不存在则清除持久化状态，避免启动已失效的渲染器
        guard FileManager.default.fileExists(atPath: path) else {
            print("[WallpaperEngineXBridge] 持久化的壁纸路径已不存在，清除状态: \(path)")
            clearPersistedState()
            lastWallpaperPath = nil
            targetScreenIDs.removeAll()
            targetScreenFingerprints.removeAll()
            return
        }

        let hasPersistedTargets = !targetScreenIDs.isEmpty || !targetScreenFingerprints.isEmpty
        let screens = hasPersistedTargets ? activeTargetScreens() : []
        // 恢复用户属性覆盖（含场景高级设置 __-prefixed 覆盖）
        let userProps = Self.mergeSceneConfigOverrides(
            SceneWallpaperPropertiesService.propertiesOverrideJSON(for: path),
            wallpaperPath: path
        )
        try? await setWallpaper(path: path, targetScreens: hasPersistedTargets && !screens.isEmpty ? screens : nil, userProperties: userProps)
    }

    // MARK: - 持久化

    private func recordRenderState(path: String, renderKind: RenderKind, screens: [NSScreen], userProperties: String?) {
        for screen in screens {
            let screenID = screen.wallpaperScreenIdentifier
            screenRenderStates[screenID] = ScreenRenderState(
                screenID: screenID,
                screenFingerprint: screen.wallpaperScreenFingerprint,
                path: path,
                renderKind: renderKind,
                userProperties: userProperties,
                cliScreenIndex: renderKind == .web ? webSlots.binding(for: screenID)?.index : nil
            )
        }
        updateControlStateFromScreenStates(preferredPath: path, preferredKind: renderKind)
        persistState()
    }

    /// 热更新属性后同步刷新内存与持久化的渲染状态快照（只替换 path 匹配的屏）。
    /// 热更新不经过 setWallpaper/recordRenderState，若不同步快照，唤醒/重插/屏变化
    /// 恢复会用改属性之前的旧 userProperties 重启进程，高级设置(__-prefixed)覆盖
    /// 只能靠 setWallpaper 内部 merge 事后补救。
    private func updateUserPropertiesInStates(path: String, userProperties: String?) {
        var changed = false
        for (screenID, state) in screenRenderStates where state.path == path {
            guard state.userProperties != userProperties else { continue }
            screenRenderStates[screenID] = ScreenRenderState(
                screenID: state.screenID,
                screenFingerprint: state.screenFingerprint,
                path: state.path,
                renderKind: state.renderKind,
                userProperties: userProperties,
                cliScreenIndex: state.cliScreenIndex
            )
            changed = true
        }
        if changed {
            updateControlStateFromScreenStates(preferredPath: path)
            persistState()
        }
    }

    private func renderState(for screen: NSScreen) -> ScreenRenderState? {
        screenRenderStates[screen.wallpaperScreenIdentifier]
            ?? {
                let matches = screenRenderStates.values.filter {
                    WallpaperScreenIdentity.fingerprintsMatch(
                        $0.screenFingerprint,
                        screen.wallpaperScreenFingerprint
                    )
                }
                return matches.count == 1 ? matches.first : nil
            }()
    }

    private func preserveRestoreState(_ states: [ScreenRenderState]) {
        guard !states.isEmpty else { return }
        if let data = try? JSONEncoder().encode(states) {
            WaifuXPreferences.shared.set(data, forKey: screenRenderStatesKey)
        }
        if let path = states.first?.path {
            WaifuXPreferences.shared.set(path, forKey: lastWallpaperPathKey)
        }
        WaifuXPreferences.shared.set(true, forKey: controllingExternalKey)
        WaifuXPreferences.shared.set(Array(states.map(\.screenID)), forKey: targetScreenIDsKey)
        WaifuXPreferences.shared.set(Array(states.map(\.screenFingerprint)), forKey: targetScreenFingerprintsKey)
    }

    private func createAudioControlURL(screenID: String) -> URL {
        let safeID = screenID.map { ch -> Character in
            ch.isLetter || ch.isNumber || ch == "-" || ch == "_" ? ch : "_"
        }
        return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("waifux-wallpaper-wgpu-audio-\(String(safeID))-\(UUID().uuidString).json")
    }

    private func createCropControlURL(screenID: String) -> URL {
        let safeID = screenID.map { ch -> Character in
            ch.isLetter || ch.isNumber || ch == "-" || ch == "_" ? ch : "_"
        }
        return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("waifux-wallpaper-wgpu-crop-\(String(safeID))-\(UUID().uuidString).json")
    }

    private func createCanvasSizeURL(screenID: String) -> URL {
        let safeID = screenID.map { ch -> Character in
            ch.isLetter || ch.isNumber || ch == "-" || ch == "_" ? ch : "_"
        }
        return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("waifux-wallpaper-wgpu-canvas-size-\(String(safeID))-\(UUID().uuidString).json")
    }

    private func createWallpaperControlURL(screenID: String) -> URL {
        let safeID = screenID.map { ch -> Character in
            ch.isLetter || ch.isNumber || ch == "-" || ch == "_" ? ch : "_"
        }
        return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("waifux-wallpaper-wgpu-wallpaper-\(String(safeID))-\(UUID().uuidString).json")
    }

    private func createImmersionControlURL(screenID: String) -> URL {
        let safeID = screenID.map { ch -> Character in
            ch.isLetter || ch.isNumber || ch == "-" || ch == "_" ? ch : "_"
        }
        return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("waifux-wallpaper-wgpu-immersion-\(String(safeID))-\(UUID().uuidString).json")
    }

    /// 热切换前删除上一张场景写出的 canvas 尺寸，避免被误用作新场景的裁切依据。
    private func invalidateCanvasSizeFile(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            print("[WallpaperEngineXBridge] ⚠️ 清除旧 canvas_size 文件失败: \(error.localizedDescription)")
        }
    }

    /// 读取 wgpu 写出的 canvas 尺寸 JSON。读不到/解析失败返回 nil（调用方 fallback 屏尺寸）。
    private func readCanvasSize(url: URL?) -> CGSize? {
        guard let url = url else { return nil }
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let w = obj["width"] as? Double, let h = obj["height"] as? Double,
              w > 0, h > 0 else { return nil }
        return CGSize(width: w, height: h)
    }

    /// 供 overlay 预览取 wgpu canvas 尺寸（scene 就绪后才有值；未就绪时用 scene.json 画布）。
    func canvasSize(for screen: NSScreen) -> CGSize? {
        if BackgroundRuntimeRole.isRemoteUI { guard let size = remoteScreens[screen.wallpaperScreenIdentifier]?["size"] as? [Double], size.count == 2 else { return nil }; return CGSize(width: size[0], height: size[1]) }
        let screenID = screen.wallpaperScreenIdentifier
        let info = screenProcesses[screenID]
            ?? screenProcesses.values.first(where: { $0.screenID == screenID })
        return cropWallpaperSize(
            screen: screen,
            path: renderState(for: screen)?.path,
            canvasSizeURL: info?.canvasSizeURL,
            allowCachedCanvas: true
        )
    }

    /// 铺满裁切用的场景尺寸：真实画布 > scene ortho > 缓存。
    private func cropWallpaperSize(
        screen: NSScreen,
        path: String?,
        canvasSizeURL: URL?,
        allowCachedCanvas: Bool
    ) -> CGSize? {
        if let size = readCanvasSize(url: canvasSizeURL) {
            return size
        }
        if let path, let size = sceneCanvasSize(forPath: path) {
            return size
        }
        if allowCachedCanvas {
            return lastCanvasSizeByScreenID[screen.wallpaperScreenIdentifier]
        }
        return nil
    }

    private func sceneCanvasSize(forPath path: String) -> CGSize? {
        if let cached = sceneCanvasSizeCache[path] { return cached }
        let size = SceneConfigOverrideService.sceneOrthogonalSize(for: path)
        sceneCanvasSizeCache[path] = size
        return size
    }

    private func writeAudioControl(url: URL, muted: Bool, paused: Bool, volume: Double) {
        let state = RendererAudioControlState(
            muted: muted,
            paused: paused,
            volume: max(0, min(1, volume))
        )
        do {
            let data = try JSONEncoder().encode(state)
            try data.write(to: url, options: .atomic)
        } catch {
            print("[WallpaperEngineXBridge] ⚠️ 写入音频控制文件失败: \(error.localizedDescription)")
        }
    }

    /// 把屏幕的最新裁切参数写入 `--crop-control` JSON 文件；wgpu 端约 200ms 拉取；暂停时在恢复后应用。
    /// crop=nil 表示移除裁切（即全图）；viewport=nil/全屏 = 无 letterbox。
    private func writeCropControl(url: URL, crop: UnitRect?, viewport: UnitRect?, presentation: Bool = false, tiled: Bool = false, colorHex: String = "000000") {
        let cropArr: [Float]? = crop.map { [Float($0.x), Float($0.y), Float($0.w), Float($0.h)] }
        let vpArr: [Float]? = viewport.map { [Float($0.x), Float($0.y), Float($0.w), Float($0.h)] }
        let components = CropLayoutEngine.parseColorHex(colorHex).components ?? [0, 0, 0, 1]
        let rgba: [Float]
        if components.count >= 4 {
            rgba = components.prefix(4).map { Float($0) }
        } else if components.count == 2 {
            rgba = [Float(components[0]), Float(components[0]), Float(components[0]), Float(components[1])]
        } else if components.count == 1 {
            rgba = [Float(components[0]), Float(components[0]), Float(components[0]), 1]
        } else {
            rgba = [0, 0, 0, 1]
        }
        let state = RendererCropControlState(crop: cropArr, viewport: vpArr, presentation: presentation, tiled: tiled,
                                             letterbox_color: rgba)
        do {
            let data = try JSONEncoder().encode(state)
            try data.write(to: url, options: .atomic)
        } catch {
            print("[WallpaperEngineXBridge] ⚠️ 写入裁切控制文件失败: \(error.localizedDescription)")
        }
    }

    /// 写入 `--wallpaper-control` JSON 文件，通知 wallpaper-wgpu 热切换壁纸或更新属性。
    /// setWallpaper=nil 时不切换壁纸，只更新属性。assets=nil 时 wgpu 自动 fallback。
    @discardableResult
    private func writeWallpaperControl(
        url: URL,
        setWallpaper: String?,
        assets: String?,
        setProperties: String?,
        upscaling: Bool? = nil,
        upscalingPercent: Int? = nil,
        effectReduction: Bool? = nil,
        perfMode: String? = nil,
        textGlass: String? = nil,
        handoff: SceneHandoffCommand? = nil
    ) -> Bool {
        var dict: [String: Any] = [:]
        // 安全交接协议 v1：带 commandSeq 的命令被渲染器按序号幂等接受。
        if let handoff {
            dict.merge(handoff.jsonFields) { _, new in new }
        }
        if let sw = setWallpaper {
            dict["setWallpaper"] = sw
        }
        if let a = assets {
            dict["assets"] = a
        }
        if let sp = setProperties, !sp.isEmpty,
           let data = sp.data(using: .utf8),
           let props = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            dict["setProperties"] = props
        }
        // 超分辨率 / 性能模式 / 文字玻璃参数
        if let upscaling = upscaling {
            dict["upscaling"] = upscaling
        }
        if let upscalingPercent = upscalingPercent {
            dict["upscaling_percent"] = upscalingPercent
        }
        if let effectReduction = effectReduction {
            dict["effect_reduction"] = effectReduction
        }
        if let perfMode = perfMode {
            dict["perfMode"] = perfMode
        }
        if let textGlass = textGlass {
            dict["textGlass"] = textGlass
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: dict, options: [])
            try data.write(to: url, options: .atomic)
            let desc: String
            if setWallpaper != nil {
                desc = "切换壁纸"
            } else if upscaling != nil || effectReduction != nil || perfMode != nil || textGlass != nil {
                desc = "更新渲染设置"
            } else {
                desc = "仅更新属性"
            }
            print("[WallpaperEngineXBridge] 已写入壁纸控制文件: \(desc)")
            return true
        } catch {
            print("[WallpaperEngineXBridge] ⚠️ 写入壁纸控制文件失败: \(error.localizedDescription)")
            return false
        }
    }

    /// 规范化存储的文字玻璃样式：全系统支持 liquid / frosted（默认 liquid）。
    nonisolated static func normalizedTextGlassStyle(_ raw: String?) -> String {
        return raw == "frosted" ? "frosted" : "liquid"
    }

    /// 规范化传给 wallpaper-wgpu 的 --text-glass / textGlass 模式值（off / liquid / frosted）。
    nonisolated static func normalizedTextGlassMode(_ raw: String?) -> String {
        switch raw {
        case "liquid", "auto":
            return "liquid"
        case "frosted":
            return "frosted"
        default:
            return "off"
        }
    }

    /// 从共享偏好解析当前生效的文字玻璃模式（off / liquid / frosted）。
    nonisolated static func resolvedTextGlassMode(defaults: UserDefaults = WaifuXPreferences.shared) -> String {
        guard defaults.bool(forKey: "wallpaper_engine_text_glass_enabled") else {
            return "off"
        }
        return normalizedTextGlassStyle(defaults.string(forKey: "wallpaper_engine_text_glass_style"))
    }

    /// 设置页「文字玻璃效果」变更 → 控制文件热推 textGlass 给运行中的渲染器
    /// （渲染器轮询控制文件，无需重载场景即可即时切换 off / liquid / frosted）。
    func applyTextGlassChange(_ mode: String) {
        let normalized = Self.normalizedTextGlassMode(mode)
        if BackgroundRuntimeRole.isRemoteUI {
            BackgroundRuntimeBridge.send("engine.textGlass", ["mode": normalized])
            return
        }
        var updatedPIDs = Set<pid_t>()
        for info in screenProcesses.values {
            guard !updatedPIDs.contains(info.pid),
                  let wcURL = info.wallpaperControlURL,
                  info.process.isRunning else { continue }
            let ok = writeWallpaperControl(
                url: wcURL,
                setWallpaper: nil,
                assets: nil,
                setProperties: nil,
                textGlass: normalized
            )
            if ok {
                updatedPIDs.insert(info.pid)
                print("[WallpaperEngineXBridge] ✅ 屏幕 \(info.screenID) 文字玻璃模式热更新: \(normalized)")
            }
        }
    }

    /// 设置页「性能模式」变更 → 控制文件热推 perfMode 给运行中的渲染器
    /// （渲染器 50ms 轮询，effect RT 精度即时切换；帧率不受影响）。
    func applyPerfModeChange(_ mode: String) {
        let allowed = ["high", "balanced", "power"]
        guard allowed.contains(mode) else { return }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        for screen in screens {
            let screenID = screen.wallpaperScreenIdentifier
            guard let info = screenProcesses[screenID] ?? screenProcesses.values.first(where: { $0.screenID == screenID }),
                  let wcURL = info.wallpaperControlURL,
                  info.process.isRunning else { continue }
            let ok = writeWallpaperControl(
                url: wcURL,
                setWallpaper: nil,
                assets: nil,
                setProperties: nil,
                perfMode: mode
            )
            if ok {
                print("[WallpaperEngineXBridge] ✅ 屏幕 \(screenID) 性能模式热更新: \(mode)")
            }
        }
    }

    private func updateRendererAudioControls(
        muted: Bool? = nil,
        paused: Bool? = nil,
        volume: Double? = nil,
        targetScreen: NSScreen? = nil
    ) {
        let mutedValue = muted ?? VideoWallpaperManager.shared.isMuted
        let pausedValue = paused ?? isExternalPaused

        if let targetScreen {
            let screenID = targetScreen.wallpaperScreenIdentifier
            guard let info = screenProcesses[screenID] ?? screenProcesses.values.first(where: { $0.screenID == screenID }) else { return }
            guard let audioControlURL = info.audioControlURL else { return }
            writeAudioControl(
                url: audioControlURL,
                muted: mutedValue,
                paused: pausedValue,
                volume: volume ?? VideoWallpaperManager.shared.volume(for: targetScreen)
            )
            return
        }

        for info in screenProcesses.values {
            guard let audioControlURL = info.audioControlURL else { continue }
            let screen = NSScreen.screens.first { $0.wallpaperScreenIdentifier == info.screenID }
            let screenVolume = volume ?? screen.map { VideoWallpaperManager.shared.volume(for: $0) } ?? 1.0
            writeAudioControl(
                url: audioControlURL,
                muted: mutedValue,
                paused: pausedValue,
                volume: screenVolume
            )
        }
    }

    private func removeRenderState(for screen: NSScreen) {
        let screenID = screen.wallpaperScreenIdentifier
        let state = renderState(for: screen)
        if let state {
            screenRenderStates.removeValue(forKey: state.screenID)
        } else {
            screenRenderStates.removeValue(forKey: screenID)
        }
    }

    /// Stop a renderer that has been detached from `screenProcesses` while its
    /// replacement was warming up behind it.
    private func stopDetachedRenderer(_ preserved: PreservedRenderer) async {
        let info = preserved.info
        screenWatchdogs[info.pid]?.cancel()
        screenWatchdogs.removeValue(forKey: info.pid)
        killAllAudioChildren(pid: info.pid)
        terminateRenderer(pid: info.pid)

        let gracefulDeadline = Date().addingTimeInterval(0.45)
        while kill(info.pid, 0) == 0 && Date() < gracefulDeadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        if kill(info.pid, 0) == 0 {
            kill(info.pid, SIGKILL)
            let killDeadline = Date().addingTimeInterval(0.30)
            while kill(info.pid, 0) == 0 && Date() < killDeadline {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }

        cleanupRendererResources(info)
        _deinitPIDs.remove(info.pid)
    }

    /// Remove the replacement and put the still-visible old renderer back into
    /// the live dictionaries. Used when the replacement never becomes ready.
    private func discardPreparedRenderersPreservingOld(
        _ preservedRenderers: [String: PreservedRenderer]
    ) async {
        for (screenID, preserved) in preservedRenderers {
            guard let current = screenProcesses[screenID],
                  current.pid != preserved.info.pid else {
                continue
            }
            await stopScreenProcess(screenID)
        }

        for (screenID, preserved) in preservedRenderers {
            screenProcesses[screenID] = preserved.info
            if let state = preserved.state {
                screenRenderStates[screenID] = state
            }
            let screen = NSScreen.screens.first {
                $0.wallpaperScreenIdentifier == screenID
            }
            if let audioControlURL = preserved.info.audioControlURL {
                writeAudioControl(
                    url: audioControlURL,
                    muted: VideoWallpaperManager.shared.isMuted,
                    paused: isExternalPaused,
                    volume: screen.map { VideoWallpaperManager.shared.volume(for: $0) } ?? 1.0
                )
            }
            _deinitPIDs.insert(preserved.info.pid)
        }
        updateControlStateFromScreenStates()
        persistState()
    }

    /// 新 renderer 就绪后，由 Helper 的快照窗口遮住旧进程退出，再淡出露出新画面。
    /// 转场由宿主统一处理，不依赖 renderer 的窗口透明度控制。
    private func commitPreparedRenderersReplacingOld(
        _ preservedRenderers: [String: PreservedRenderer]
    ) async {
        let screens = NSScreen.screens.filter {
            preservedRenderers[$0.wallpaperScreenIdentifier] != nil
        }
        var didTeardownOldContent = false
        await WallpaperCrossTypeTransitionCoordinator.shared.commitPreparedContent(on: screens) {
            didTeardownOldContent = true
            for preserved in preservedRenderers.values {
                await self.stopDetachedRenderer(preserved)
            }
        }
        // 新请求可能在快照提交前作废转场。旧进程已经脱离 screenProcesses，
        // 仍需回收，避免留下无人管理的 renderer；不触碰新请求的活跃进程。
        if !didTeardownOldContent {
            for preserved in preservedRenderers.values {
                await stopDetachedRenderer(preserved)
            }
        }
    }

    private func cleanupRendererResources(_ info: ScreenProcessInfo) {
        try? info.logFile?.close()
        if let audioControlURL = info.audioControlURL {
            try? FileManager.default.removeItem(at: audioControlURL)
        }
        if let cropControlURL = info.cropControlURL {
            try? FileManager.default.removeItem(at: cropControlURL)
        }
        if let canvasSizeURL = info.canvasSizeURL {
            try? FileManager.default.removeItem(at: canvasSizeURL)
        }
        if let wallpaperControlURL = info.wallpaperControlURL {
            try? FileManager.default.removeItem(at: wallpaperControlURL)
        }
        if let immersionControlURL = info.immersionControlURL {
            try? FileManager.default.removeItem(at: immersionControlURL)
        }
    }

    private static func legacyCLIScreenIndex(for screen: NSScreen) -> Int? {
        // 与 wallpaperengine-cli daemon 使用同一套稳定顺序，避免系统枚举打乱后
        // App 与 daemon 的 screen 索引指向不同物理显示器。
        WallpaperScreenIdentity.stableIndex(of: screen)
    }

    private func removeScreenProcess(_ screenID: String) {
        if let info = screenProcesses.removeValue(forKey: screenID) {
            cleanupRendererResources(info)
            // 交接 session 只属于启动它的那个 pid；先比对所有权再删。
            if let session = sceneHandoffSessions[screenID], session.pid == info.pid {
                sceneHandoffSessions.removeValue(forKey: screenID)
                try? FileManager.default.removeItem(at: session.statusURL)
            }
        }
    }

    private func closeRendererLogs() {
        for info in screenProcesses.values {
            try? info.logFile?.close()
            if let audioControlURL = info.audioControlURL {
                try? FileManager.default.removeItem(at: audioControlURL)
            }
            if let cropControlURL = info.cropControlURL {
                try? FileManager.default.removeItem(at: cropControlURL)
            }
            if let canvasSizeURL = info.canvasSizeURL {
                try? FileManager.default.removeItem(at: canvasSizeURL)
            }
            if let immersionControlURL = info.immersionControlURL {
                try? FileManager.default.removeItem(at: immersionControlURL)
            }
        }
    }

    private func updateControlStateFromScreenStates(preferredPath: String? = nil, preferredKind: RenderKind? = nil) {
        let onlineScreens = NSScreen.screens
        let onlineIDs = Set(onlineScreens.map(\.wallpaperScreenIdentifier))
        let onlineFingerprints = Set(onlineScreens.map(\.wallpaperScreenFingerprint))

        // 断屏后仍可能保留 orphan render state 供重插恢复；
        // 控制标志与 target ID 只看当前在线屏 + 存活进程。
        let onlineStates = screenRenderStates.values.filter { state in
            onlineIDs.contains(state.screenID) || onlineFingerprints.contains(state.screenFingerprint)
        }
        targetScreenIDs = Set(onlineStates.map(\.screenID)).union(Set(screenProcesses.keys))
        targetScreenFingerprints = Set(screenRenderStates.values.map(\.screenFingerprint))
        isControllingExternalEngine = !onlineStates.isEmpty || !screenProcesses.isEmpty

        if let preferredPath {
            lastWallpaperPath = preferredPath
        } else {
            lastWallpaperPath = onlineStates.first?.path
                ?? screenRenderStates.values.first?.path
        }
        if let preferredKind {
            activeRenderKind = preferredKind
        } else {
            activeRenderKind = onlineStates.first?.renderKind
                ?? screenRenderStates.values.first?.renderKind
        }
        if !isControllingExternalEngine {
            isExternalPaused = false
            if screenRenderStates.isEmpty {
                activeRenderKind = nil
                lastAppliedScreenConfigurations.removeAll()
            } else {
                // 仅剩断屏恢复态：清几何签名，避免误用旧多屏配置
                lastAppliedScreenConfigurations = currentTargetScreenConfigurations()
            }
        } else {
            lastAppliedScreenConfigurations = currentTargetScreenConfigurations()
        }
    }

    private func persistedScreenRenderStates() -> [ScreenRenderState]? {
        guard let data = WaifuXPreferences.shared.data(forKey: screenRenderStatesKey),
              let states = try? JSONDecoder().decode([ScreenRenderState].self, from: data) else {
            return nil
        }
        return states
    }

    private func screenForPersistedState(_ state: ScreenRenderState) -> NSScreen? {
        NSScreen.screens.first { $0.wallpaperScreenIdentifier == state.screenID }
            ?? {
                let matches = NSScreen.screens.filter {
                    WallpaperScreenIdentity.fingerprintsMatch(
                        $0.wallpaperScreenFingerprint,
                        state.screenFingerprint
                    )
                }
                return matches.count == 1 ? matches.first : nil
            }()
    }

    private func persistState() {
        if !screenRenderStates.isEmpty {
            if let data = try? JSONEncoder().encode(Array(screenRenderStates.values)) {
                WaifuXPreferences.shared.set(data, forKey: screenRenderStatesKey)
            }
            if let path = lastWallpaperPath ?? screenRenderStates.values.first?.path {
                WaifuXPreferences.shared.set(path, forKey: lastWallpaperPathKey)
            }
            WaifuXPreferences.shared.set(true, forKey: controllingExternalKey)
            WaifuXPreferences.shared.set(Array(targetScreenIDs), forKey: targetScreenIDsKey)
            WaifuXPreferences.shared.set(Array(targetScreenFingerprints), forKey: targetScreenFingerprintsKey)
        } else if let path = lastWallpaperPath, isControllingExternalEngine {
            WaifuXPreferences.shared.set(path, forKey: lastWallpaperPathKey)
            WaifuXPreferences.shared.set(isControllingExternalEngine, forKey: controllingExternalKey)
            WaifuXPreferences.shared.set(Array(targetScreenIDs), forKey: targetScreenIDsKey)
            WaifuXPreferences.shared.set(Array(targetScreenFingerprints), forKey: targetScreenFingerprintsKey)
        } else {
            clearPersistedState()
        }
    }

    private func clearPersistedState() {
        WaifuXPreferences.shared.removeObject(forKey: lastWallpaperPathKey)
        WaifuXPreferences.shared.removeObject(forKey: controllingExternalKey)
        WaifuXPreferences.shared.removeObject(forKey: targetScreenIDsKey)
        WaifuXPreferences.shared.removeObject(forKey: targetScreenFingerprintsKey)
        WaifuXPreferences.shared.removeObject(forKey: screenRenderStatesKey)
    }

    /// 检查 wallpaper-wgpu 是否正在管理指定屏幕
    func isManaging(screen: NSScreen) -> Bool {
        if BackgroundRuntimeRole.isRemoteUI { return remoteScreens[screen.wallpaperScreenIdentifier] != nil }
        return screenRenderStates[screen.wallpaperScreenIdentifier] != nil ||
        {
            let matches = screenRenderStates.values.filter {
                WallpaperScreenIdentity.fingerprintsMatch(
                    $0.screenFingerprint,
                    screen.wallpaperScreenFingerprint
                )
            }
            return matches.count == 1
        }() ||
        targetScreenIDs.contains(screen.wallpaperScreenIdentifier) ||
        WallpaperScreenIdentity.containsFingerprint(
            targetScreenFingerprints,
            matching: screen.wallpaperScreenFingerprint
        )
    }

    /// 过渡预热只应保留当前真正可见的 renderer，不能把用于重启恢复的持久化
    /// target/render state 当作活跃窗口。Scene 进程退出后状态可能短暂滞留；若仍
    /// 按跨类型处理，新视频的黑色预热窗会直接暴露在桌面上，看起来像长黑场。
    func hasLivePresentation(on screen: NSScreen) -> Bool {
        if BackgroundRuntimeRole.isRemoteUI { return remoteScreens[screen.wallpaperScreenIdentifier]?["live"] as? Bool ?? false }
        processPendingTermination()
        let state = renderState(for: screen)
        if state?.renderKind == .web {
            return isControllingExternalEngine && boundWebIndex(for: screen) != nil && Self.activeWebDaemonPID() != nil
        }

        let screenID = screen.wallpaperScreenIdentifier
        let processInfo = screenProcesses[screenID]
            ?? state.flatMap { screenProcesses[$0.screenID] }
            ?? screenProcesses.values.first(where: { $0.screenID == screenID })
            ?? screenProcesses.values.first(where: {
                $0.screenID == state?.screenID
            })
        guard let processInfo else { return false }
        // SIGSTOP'd Scene processes still own a desktop window. `isRunning`
        // can briefly lie after a stop/restart race; the pid check is enough.
        return kill(processInfo.pid, 0) == 0
    }

    /// Web 的管理状态会持久化用于启动恢复，不能单靠它判断桌面上是否仍有窗口。
    /// daemon PID 不存在时应按“无旧 renderer”处理，否则新视频会误走跨类型预热，
    /// 将尚未提交的黑色窗口直接留在桌面上。
    private static var isLegacyDaemonRunning: Bool {
        let pidPath = "/tmp/wallpaperengine-cli.pid"
        guard let pidText = try? String(contentsOfFile: pidPath, encoding: .utf8),
              let pid = pid_t(pidText.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0 else { return false }
        return kill(pid, 0) == 0
    }

    /// 该屏的外部引擎是否为 web 壁纸（web 暂不支持可视区域调节）。
    func isWebWallpaperOn(screen: NSScreen) -> Bool {
        if BackgroundRuntimeRole.isRemoteUI { return remoteScreens[screen.wallpaperScreenIdentifier]?["web"] as? Bool ?? false }
        guard isManaging(screen: screen) else { return false }
        let id = screen.wallpaperScreenIdentifier
        if let state = screenRenderStates[id], state.renderKind == .web { return true }
        if let state = screenRenderStates.values.first(where: { $0.screenFingerprint == screen.wallpaperScreenFingerprint }),
           state.renderKind == .web { return true }
        return false
    }

    /// 检查一组屏幕 ID 中是否有被外部引擎管理的屏幕
    func shouldPauseForFullscreenCoveredScreenIDs(_ coveredIDs: Set<String>) -> Bool {
        !coveredIDs.isDisjoint(with: targetScreenIDs)
    }

    /// 批量更新持久化状态中的壁纸路径（目录迁移后调用）
    func bulkUpdatePaths(oldPrefix: String, newPrefix: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("engine.paths", ["old": oldPrefix, "new": newPrefix]); return }

        if var states = persistedScreenRenderStates(), !states.isEmpty {
            var changed = false
            states = states.map { state in
                guard state.path.hasPrefix(oldPrefix) else { return state }
                changed = true
                return ScreenRenderState(
                    screenID: state.screenID,
                    screenFingerprint: state.screenFingerprint,
                    path: newPrefix + String(state.path.dropFirst(oldPrefix.count)),
                    renderKind: state.renderKind,
                    userProperties: state.userProperties,
                    cliScreenIndex: state.cliScreenIndex
                )
            }
            if changed, let data = try? JSONEncoder().encode(states) {
                WaifuXPreferences.shared.set(data, forKey: screenRenderStatesKey)
            }
        }
        guard let path = WaifuXPreferences.shared.string(forKey: lastWallpaperPathKey) else { return }
        if path.hasPrefix(oldPrefix) {
            let newPath = newPrefix + String(path.dropFirst(oldPrefix.count))
            WaifuXPreferences.shared.set(newPath, forKey: lastWallpaperPathKey)
            lastWallpaperPath = newPath
            print("[WallpaperEngineXBridge] Updated persisted path from \(oldPrefix) to \(newPrefix)")
        }
    }

    /// 单个壁纸或目录重命名后，更新持久化与内存中的渲染路径，并对受影响的在线屏幕平滑重载
    /// （Web WKWebView 子资源路径依赖目录名，不重载会 404；Scene 重载同步新资产路径）。
    @MainActor
    func updateItemPath(from oldPath: String, to newPath: String) {
        guard !oldPath.isEmpty, !newPath.isEmpty, oldPath != newPath else { return }

        // 1. 更新持久化状态
        if let states = persistedScreenRenderStates(), !states.isEmpty {
            var persistedChanged = false
            let updatedStates = states.map { state -> ScreenRenderState in
                guard let updated = WorkshopPathIdentity.replacingPathPrefix(state.path, from: oldPath, to: newPath) else {
                    return state
                }
                persistedChanged = true
                return ScreenRenderState(
                    screenID: state.screenID,
                    screenFingerprint: state.screenFingerprint,
                    path: updated,
                    renderKind: state.renderKind,
                    userProperties: state.userProperties,
                    cliScreenIndex: state.cliScreenIndex
                )
            }
            if persistedChanged, let data = try? JSONEncoder().encode(updatedStates) {
                WaifuXPreferences.shared.set(data, forKey: screenRenderStatesKey)
            }
        }
        if let persistedPath = WaifuXPreferences.shared.string(forKey: lastWallpaperPathKey),
           let updated = WorkshopPathIdentity.replacingPathPrefix(persistedPath, from: oldPath, to: newPath) {
            WaifuXPreferences.shared.set(updated, forKey: lastWallpaperPathKey)
        }

        // 2. 更新内存中的路径映射，并记录需要重载的受影响屏幕
        var inMemoryChanged = false
        var lastPathChanged = false
        if let current = lastWallpaperPath,
           let updated = WorkshopPathIdentity.replacingPathPrefix(current, from: oldPath, to: newPath) {
            lastWallpaperPath = updated
            lastPathChanged = true
            inMemoryChanged = true
        }

        var affectedStates: [ScreenRenderState] = []
        for (screenID, state) in Array(screenRenderStates) {
            guard let updated = WorkshopPathIdentity.replacingPathPrefix(state.path, from: oldPath, to: newPath) else {
                continue
            }
            let nextState = ScreenRenderState(
                screenID: state.screenID,
                screenFingerprint: state.screenFingerprint,
                path: updated,
                renderKind: state.renderKind,
                userProperties: state.userProperties,
                cliScreenIndex: state.cliScreenIndex
            )
            screenRenderStates[screenID] = nextState
            affectedStates.append(nextState)
            inMemoryChanged = true
        }

        for (screenID, record) in Array(pendingSceneRecoveries) {
            if let updated = WorkshopPathIdentity.replacingPathPrefix(record.path, from: oldPath, to: newPath) {
                var nextRecord = record
                nextRecord.path = updated
                pendingSceneRecoveries[screenID] = nextRecord
            }
        }

        let matchingCanvasKeys = sceneCanvasSizeCache.keys.compactMap { key -> (String, String)? in
            guard let updated = WorkshopPathIdentity.replacingPathPrefix(key, from: oldPath, to: newPath) else {
                return nil
            }
            return (key, updated)
        }
        for (oldKey, newKey) in matchingCanvasKeys {
            if let cached = sceneCanvasSizeCache.removeValue(forKey: oldKey) {
                sceneCanvasSizeCache[newKey] = cached
            }
        }

        if BackgroundRuntimeRole.isRemoteUI {
            for (screenID, info) in Array(remoteScreens) {
                if let path = info["path"] as? String,
                   let updated = WorkshopPathIdentity.replacingPathPrefix(path, from: oldPath, to: newPath) {
                    var nextInfo = info
                    nextInfo["path"] = updated
                    remoteScreens[screenID] = nextInfo
                }
            }
            return
        }

        if inMemoryChanged && (isControllingExternalEngine || !screenRenderStates.isEmpty) {
            persistState()
        }

        // 3. 若有屏幕正处于在线运行态且路径发生变化，按屏平滑重载并保留暂停/静音/音量状态
        guard isControllingExternalEngine, !isTerminating else { return }

        let wasGlobalPaused = isExternalPaused
        let pausedScreenIDs = perScreenPausedScreenIDs

        let reloadTargets: [(screen: NSScreen, state: ScreenRenderState)] = {
            if !affectedStates.isEmpty {
                return affectedStates.compactMap { state in
                    guard let screen = screenForPersistedState(state) else { return nil }
                    return (screen, state)
                }
            }
            if lastPathChanged, screenRenderStates.isEmpty,
               let updatedPath = lastWallpaperPath,
               let kind = activeRenderKind {
                return activeTargetScreens().map { screen in
                    (
                        screen,
                        ScreenRenderState(
                            screenID: screen.wallpaperScreenIdentifier,
                            screenFingerprint: screen.wallpaperScreenFingerprint,
                            path: updatedPath,
                            renderKind: kind,
                            userProperties: nil,
                            cliScreenIndex: nil
                        )
                    )
                }
            }
            return []
        }()

        guard !reloadTargets.isEmpty else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            var reloadedScreenIDs: [String] = []

            for target in reloadTargets {
                guard !Task.isCancelled, !self.isTerminating, self.isControllingExternalEngine else { return }
                let screen = target.screen
                let state = target.state
                let screenID = screen.wallpaperScreenIdentifier

                // 若在异步等待期间用户已切换为别的壁纸，跳过以免覆盖用户新选择
                if let liveState = self.renderState(for: screen), liveState.path != state.path {
                    continue
                }

                let userProperties: String? = state.renderKind == .scene
                    ? Self.mergeSceneConfigOverrides(
                        state.userProperties ?? SceneWallpaperPropertiesService.propertiesOverrideJSON(for: state.path),
                        wallpaperPath: state.path
                    )
                    : state.userProperties

                do {
                    try await self.setWallpaper(
                        path: state.path,
                        targetScreens: [screen],
                        userProperties: userProperties,
                        forceRestart: true,
                        preserveAutoPauseState: true,
                        preserveExistingRendererUntilReady: state.renderKind == .scene
                    )
                    reloadedScreenIDs.append(screenID)
                } catch is CancellationError {
                    return
                } catch {
                    AppLogger.error(.wallpaper, "WallpaperEngineX rename reload failed", metadata: [
                        "screen": screenID,
                        "kind": state.renderKind.rawValue,
                        "path": state.path,
                        "error": error.localizedDescription
                    ])
                }
            }

            guard !reloadedScreenIDs.isEmpty, self.isControllingExternalEngine, !self.isTerminating else { return }

            if wasGlobalPaused {
                self.pauseWallpaper(reason: "rename-reload")
            } else {
                for screenID in reloadedScreenIDs where pausedScreenIDs.contains(screenID) {
                    self.pauseWallpaper(for: screenID, reason: "rename-reload")
                }
            }
        }
    }


    /// 检查是否有可恢复的持久化实时渲染壁纸状态
    func hasPersistedRestoreState() -> Bool {
        if let data = WaifuXPreferences.shared.data(forKey: screenRenderStatesKey),
           let states = try? JSONDecoder().decode([ScreenRenderState].self, from: data),
           !states.isEmpty {
            return true
        }
        return WaifuXPreferences.shared.bool(forKey: controllingExternalKey)
            && WaifuXPreferences.shared.string(forKey: lastWallpaperPathKey) != nil
    }

    func hasPersistedRestoreState(for screen: NSScreen) -> Bool {
        let screenID = screen.wallpaperScreenIdentifier
        let fingerprint = screen.wallpaperScreenFingerprint
        if let data = WaifuXPreferences.shared.data(forKey: screenRenderStatesKey),
           let states = try? JSONDecoder().decode([ScreenRenderState].self, from: data),
           states.contains(where: {
               $0.screenID == screenID
                   || WallpaperScreenIdentity.fingerprintsMatch(
                       $0.screenFingerprint,
                       fingerprint
                   )
           }) {
            return true
        }

        guard WaifuXPreferences.shared.bool(forKey: controllingExternalKey),
              WaifuXPreferences.shared.string(forKey: lastWallpaperPathKey) != nil else {
            return false
        }
        let targetIDs = Set(WaifuXPreferences.shared.stringArray(forKey: targetScreenIDsKey) ?? [])
        let targetFingerprints = Set(WaifuXPreferences.shared.stringArray(forKey: targetScreenFingerprintsKey) ?? [])
        return targetIDs.contains(screenID)
            || WallpaperScreenIdentity.containsFingerprint(
                targetFingerprints,
                matching: fingerprint
            )
    }

    func restorePreviousWallpaperIfAvailable(for screen: NSScreen) async -> Bool {
        if BackgroundRuntimeRole.isRemoteUI { return (try? await BackgroundRuntimeBridge.request("engine.restorePrevious", ["screen": screen])["success"] as? Bool) ?? false }

        // 注意用无参版本做存在性检查：虚拟/无序列号外接屏的连接指纹每次连接都
        // 可能变化，按屏精确匹配的版本会直接把恢复入口挡死（表现为副屏每次重连
        // 都被当成「新显示器」弹窗、renderer 永不恢复）。
        guard hasPersistedRestoreState() || isManaging(screen: screen) else {
            return false
        }

        let screenID = screen.wallpaperScreenIdentifier
        let fingerprint = screen.wallpaperScreenFingerprint

        // 断线清理会停掉运行时但保留 restore state；重插时必须真正重新 setWallpaper，
        // 不能仅因 isManaging（state 仍在）就当作已恢复。
        let existingState = screenRenderStates[screenID]
            ?? {
                let matches = screenRenderStates.values.filter {
                    WallpaperScreenIdentity.fingerprintsMatch($0.screenFingerprint, fingerprint)
                }
                return matches.count == 1 ? matches.first : nil
            }()
            ?? {
                let matches = (persistedScreenRenderStates() ?? []).filter {
                    $0.screenID == screenID
                        || WallpaperScreenIdentity.fingerprintsMatch($0.screenFingerprint, fingerprint)
                }
                return matches.count == 1 ? matches.first : nil
            }()
            ?? {
                // 第四层（虚拟屏宽松认领）：指纹全 miss 时，仅当当前恰好只有一块
                // 外接屏、且「不属于任何在线屏」的持久化 state 也恰好一个时，才认领。
                // 多外接屏时宁可放弃恢复也不猜（宁丢不换）。
                let externalCount = NSScreen.screens.filter { !$0.isBuiltInDisplay }.count
                guard externalCount == 1 else { return nil }
                let onlineIDs = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier))
                let onlineFingerprints = Set(NSScreen.screens.map(\.wallpaperScreenFingerprint))
                let candidates = (persistedScreenRenderStates() ?? []).filter { state in
                    !onlineIDs.contains(state.screenID)
                        && !onlineFingerprints.contains(state.screenFingerprint)
                }
                let uniqueKeys = Set(candidates.map { "\($0.screenID)|\($0.screenFingerprint)" })
                guard uniqueKeys.count == 1, let state = candidates.first else { return nil }
                print("[WallpaperEngineXBridge] 虚拟外接屏指纹已变化，按唯一离线 state 宽松恢复: \(state.screenID) → \(screenID)")
                return state
            }()

        if let state = existingState, FileManager.default.fileExists(atPath: state.path) {
            let hasLiveRuntime: Bool = {
                if state.renderKind == .scene {
                    return screenProcesses[screenID] != nil
                        || screenProcesses.values.contains { $0.screenID == screenID }
                }
                // web：无独立进程字典，以 render state + 控制标志近似；重插一律重新 set 更稳妥
                return false
            }()

            if !hasLiveRuntime {
                let userProps = Self.mergeSceneConfigOverrides(
                    state.userProperties
                        ?? SceneWallpaperPropertiesService.propertiesOverrideJSON(for: state.path),
                    wallpaperPath: state.path
                )
                do {
                    try await setWallpaper(
                        path: state.path,
                        targetScreens: [screen],
                        userProperties: userProps,
                        forceRestart: true,
                        preserveAutoPauseState: state.renderKind == .web
                    )
                    print("[WallpaperEngineXBridge] Restored previous live wallpaper for reconnected display: \(screen.localizedName)")
                    return isManaging(screen: screen)
                } catch {
                    print("[WallpaperEngineXBridge] ⚠️ 重插恢复失败 \(screen.localizedName): \(error.localizedDescription)")
                    return false
                }
            }
            return true
        }

        if !isManaging(screen: screen) {
            await restoreIfNeeded()
        }
        let restored = isManaging(screen: screen)
        if restored {
            print("[WallpaperEngineXBridge] Restored previous live wallpaper for reconnected display: \(screen.localizedName)")
        }
        return restored
    }

    /// Forget a disconnected display while leaving every other Scene/Web render
    /// and the shared Web daemon intact. Stopping the daemon here would blank
    /// unrelated Web wallpaper screens.
    ///
    /// 仅在调用方明确要求“忘掉”该屏（例如用户选择不用壁纸）时使用。
    /// 显示器热拔插的运行时回收请走 `cleanupOrphanedScreenRuntimes`，
    /// 以便保留 fingerprint 状态供重插恢复。
    func discardPersistedWallpaperState(screenID: String, fingerprint: String) async {
        if BackgroundRuntimeRole.isRemoteUI { _ = try? await BackgroundRuntimeBridge.request("engine.discard", ["id": screenID, "fingerprint": fingerprint]); return }

        invalidateWakeRecovery(screenIDs: [screenID], fingerprints: [fingerprint])
        // 先停掉该屏的运行时（scene 进程 / web daemon），再清持久化
        await stopRuntimeForDisconnectedScreen(screenID: screenID, fingerprint: fingerprint)

        screenRenderStates = screenRenderStates.filter {
            $0.value.screenID != screenID && $0.value.screenFingerprint != fingerprint
        }
        targetScreenIDs.remove(screenID)
        targetScreenFingerprints.remove(fingerprint)
        perScreenPausedScreenIDs.remove(screenID)
        displaySleepPausedScreenIDs.remove(screenID)
        updateControlStateFromScreenStates()
        ensureAudioRelayMatchesActiveWallpaper()
        persistState()
    }

    /// 显示器断开后：停掉已不在 `NSScreen.screens` 上的 scene/web 运行时。
    /// 持久化 `screenRenderStates` 按 fingerprint 保留，便于重插后 restore。
    /// 不得 stop 整 daemon，避免误伤其它仍在线屏上的 web 壁纸。
    @discardableResult
    private func cleanupOrphanedScreenRuntimes() async -> Bool {
        // 唤醒枚举短暂缺屏不能当真实断屏；稳定恢复窗口结束后由普通通知统一回收。
        guard wakeRecoveryTask == nil, !isDisplayAsleep else { return false }
        let currentScreenIDs = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier))
        let currentFingerprints = Set(NSScreen.screens.map(\.wallpaperScreenFingerprint))

        // 同一物理显示器可能被 WindowServer 重编号（screenID 5→6 漂移，虚拟/
        // 无序列号外接屏高频出现）。旧 screenID 键上的进程如果其指纹仍在当前
        // 指纹集合里，说明物理屏还在线——把运行时迁移到新 screenID（rekey），
        // 绝不能当孤儿杀掉：日志实锤「杀掉→用户重设→又杀」的死循环。
        var rekeyedScreens: [String] = []
        for (oldID, var info) in screenProcesses where !currentScreenIDs.contains(oldID) {
            guard let matchedScreen = NSScreen.screens.first(where: { screen in
                guard let state = screenRenderStates[oldID] else { return false }
                return state.screenFingerprint == screen.wallpaperScreenFingerprint
            }) ?? NSScreen.screens.first(where: { screen in
                // state 键可能已随 relink 换新：按进程内记录的旧 screenID 找 state
                guard let state = screenRenderStates.values.first(where: { $0.screenID == oldID })
                else { return false }
                return state.screenFingerprint == screen.wallpaperScreenFingerprint
            }) else { continue }
            let newID = matchedScreen.wallpaperScreenIdentifier
            guard newID != oldID, screenProcesses[newID] == nil else { continue }

            info.screenID = newID
            screenProcesses[newID] = info
            screenProcesses.removeValue(forKey: oldID)
            if let oldState = screenRenderStates[oldID] {
                screenRenderStates[newID] = ScreenRenderState(
                    screenID: newID,
                    screenFingerprint: oldState.screenFingerprint,
                    path: oldState.path,
                    renderKind: oldState.renderKind,
                    userProperties: oldState.userProperties,
                    cliScreenIndex: oldState.cliScreenIndex
                )
                screenRenderStates.removeValue(forKey: oldID)
            }
            if perScreenPausedScreenIDs.contains(oldID) {
                perScreenPausedScreenIDs.remove(oldID)
                perScreenPausedScreenIDs.insert(newID)
            }
            if displaySleepPausedScreenIDs.remove(oldID) != nil {
                displaySleepPausedScreenIDs.insert(newID)
            }
            targetScreenIDs.remove(oldID)
            targetScreenIDs.insert(newID)
            rekeyedScreens.append("\(oldID)->\(newID)")
        }
        if !rekeyedScreens.isEmpty {
            AppLogger.error(.wallpaper, "WallpaperEngineX rekeyed renderers after screen renumbering", metadata: [
                "rekeyed": rekeyedScreens.sorted().joined(separator: ","),
                "currentScreens": currentScreenIDs.sorted().joined(separator: ",")
            ])
        }

        var orphanStates: [ScreenRenderState] = []
        var seenKeys = Set<String>()
        for state in screenRenderStates.values {
            let stillOnline = currentScreenIDs.contains(state.screenID)
                || currentFingerprints.contains(state.screenFingerprint)
            guard !stillOnline else { continue }
            let key = "\(state.screenID)|\(state.screenFingerprint)"
            guard seenKeys.insert(key).inserted else { continue }
            orphanStates.append(state)
        }

        // 进程字典里也可能残留已断屏的 scene 进程（state 已丢但进程还在）。
        // 保守兜底：state 丢失无法做指纹复核时，再退回纯 screenID 判定。
        let orphanProcessIDs = screenProcesses.keys.filter { screenID in
            guard !currentScreenIDs.contains(screenID) else { return false }
            let fingerprintsInStates = screenRenderStates.values
                .filter { $0.screenID == screenID }
                .map(\.screenFingerprint)
            return fingerprintsInStates.allSatisfy { !currentFingerprints.contains($0) }
        }

        guard !orphanStates.isEmpty || !orphanProcessIDs.isEmpty else { return false }

        // 返回值语义 = 「本次真的回收了运行时」。合盖/显示器切换后，内建屏的
        // 离线 state 会留在字典里（供重插恢复），每次屏幕参数通知都会被重新判成
        // 孤儿；这种幂等空清理若也返回 true，调用方会驱动在线屏 renderer 每
        // 18~30s 无谓重启一轮（09-24 用户机日志实锤 pid 7520→7537→7548→7581）。
        var didStopRuntime = false

        AppLogger.error(.wallpaper, "WallpaperEngineX cleaning orphaned screen runtimes", metadata: [
            "orphanStates": orphanStates.map { "\($0.screenID):\($0.renderKind.rawValue)" }.joined(separator: ","),
            "orphanProcesses": orphanProcessIDs.sorted().joined(separator: ","),
            "currentScreens": currentScreenIDs.sorted().joined(separator: ",")
        ])

        for state in orphanStates {
            // 前一屏的异步停止期间，显示器可能重新接入或被新请求接管。
            guard !isSettingWallpaper, !isDisplayAsleep, wakeRecoveryTask == nil,
                  !NSScreen.screens.contains(where: { $0.wallpaperScreenIdentifier == state.screenID
                      || $0.wallpaperScreenFingerprint == state.screenFingerprint }) else { continue }
            perScreenPausedScreenIDs.remove(state.screenID)
            if await stopRuntimeForDisconnectedScreen(screenID: state.screenID, fingerprint: state.screenFingerprint) {
                didStopRuntime = true
            }
        }

        for screenID in orphanProcessIDs where screenProcesses[screenID] != nil {
            didStopRuntime = true
            await stopScreenProcessKeepingRestoreState(screenID)
            perScreenPausedScreenIDs.remove(screenID)
        }

        // 目标 ID 集合去掉已不在线的 screenID（fingerprint 保留供重插）
        targetScreenIDs = targetScreenIDs.intersection(NSScreen.screens.map(\.wallpaperScreenIdentifier))
        // 仅用仍在线屏 + 保留的 orphan 持久化 state 刷新控制标志
        updateControlStateFromScreenStates()
        ensureAudioRelayMatchesActiveWallpaper()
        // 注意：不 persist 删除 orphan state；persist 只同步当前控制标志与仍在线映射
        persistStateKeepingDisconnectedRestoreStates()
        if !didStopRuntime {
            AppLogger.debug(.wallpaper, "WallpaperEngineX 重复孤儿清理已合并(无运行时可回收,不触发在线屏重启)", metadata: [
                "orphanStates": orphanStates.map { "\($0.screenID):\($0.renderKind.rawValue)" }.joined(separator: ","),
                "currentScreens": currentScreenIDs.sorted().joined(separator: ",")
            ])
        }
        return didStopRuntime
    }

    /// 停掉已断开屏的 scene 进程或 web 渲染，保留 `screenRenderStates` 供恢复。
    @discardableResult
    private func stopRuntimeForDisconnectedScreen(
        screenID: String,
        fingerprint: String
    ) async -> Bool {
        // 只认仍属于旧屏的运行时。历史索引可能是另一块屏刚刚 set 成功的槽位；
        // 无绑定时不发命令，也不猜测、遍历其它槽位。
        let binding = webSlots.binding(for: screenID)
        let stop = binding?.fingerprint == fingerprint ? stopWebSlot(for: screenID) : nil
        var stopped = stop != nil
        // scene: wallpaper-wgpu 每屏独立进程
        if screenProcesses[screenID] != nil {
            await stopScreenProcessKeepingRestoreState(screenID)
            stopped = true
        } else if let matched = screenProcesses.first(where: { entry in
            entry.value.screenID == screenID
                || screenRenderStates[entry.key]?.screenFingerprint == fingerprint
        }) {
            await stopScreenProcessKeepingRestoreState(matched.key)
            stopped = true
        }
        await stop?.value
        return stopped
    }

    /// 停止指定屏 scene 进程，但不从 `screenRenderStates` 删除（断屏保留恢复态）。
    private func stopScreenProcessKeepingRestoreState(_ screenID: String) async {
        guard let info = screenProcesses[screenID] else {
            print("[WallpaperEngineXBridge] stopScreenProcessKeepingRestoreState: 屏幕 \(screenID) 无活跃进程，跳过")
            return
        }
        print("[WallpaperEngineXBridge] stopScreenProcessKeepingRestoreState: 停止屏幕 \(screenID) 渲染进程 (pid=\(info.pid))，保留恢复状态")

        screenWatchdogs[info.pid]?.cancel()
        screenWatchdogs.removeValue(forKey: info.pid)
        killAllAudioChildren(pid: info.pid)
        terminateRenderer(pid: info.pid)

        let pid = info.pid
        let watchdog = DispatchWorkItem {
            if kill(pid, 0) == 0 {
                print("[WallpaperEngineXBridge] 断屏 renderer 未及时退出，发送 SIGKILL (pid=\(pid))")
                kill(pid, SIGKILL)
            }
        }
        screenWatchdogs[pid] = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: watchdog)

        removeScreenProcess(screenID)
        _deinitPIDs.remove(pid)
        processPendingTermination()
    }

    /// 持久化时保留已断屏的 render state（仅按 fingerprint 识别的历史屏），
    /// 以便外接屏重插后 `restorePreviousWallpaperIfAvailable` 能找回 path。
    private func persistStateKeepingDisconnectedRestoreStates() {
        // 合并：内存中的全量 screenRenderStates（含 orphan）+ 目标集合
        if !screenRenderStates.isEmpty {
            if let data = try? JSONEncoder().encode(Array(screenRenderStates.values)) {
                WaifuXPreferences.shared.set(data, forKey: screenRenderStatesKey)
            }
            if let path = lastWallpaperPath ?? screenRenderStates.values.first?.path {
                WaifuXPreferences.shared.set(path, forKey: lastWallpaperPathKey)
            }
            WaifuXPreferences.shared.set(!screenRenderStates.isEmpty, forKey: controllingExternalKey)
            // target IDs 只写当前在线的；fingerprint 写全量以便重插匹配
            let onlineIDs = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier))
            let onlineTargetIDs = targetScreenIDs.intersection(onlineIDs)
            let allFingerprints = Set(screenRenderStates.values.map(\.screenFingerprint))
                .union(targetScreenFingerprints)
            WaifuXPreferences.shared.set(Array(onlineTargetIDs), forKey: targetScreenIDsKey)
            WaifuXPreferences.shared.set(Array(allFingerprints), forKey: targetScreenFingerprintsKey)
            targetScreenFingerprints = allFingerprints
        } else {
            clearPersistedState()
        }
    }

    // MARK: - 二进制查找

    /// 解析 bundled `wallpaper-wgpu` 可执行文件路径
    nonisolated static func resolvedCLIExecutableURL() -> URL? {
        if let updated = RendererComponentStore.executableURL(.wgpu) { return updated }
        for candidate in WaifuXHostBundle.resourceCandidates(named: "wallpaper-wgpu")
        where FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        // 1. Bundle 内（folder reference 场景）
        if let url = Bundle.main.url(forResource: "wallpaper-wgpu", withExtension: nil) {
            print("[WallpaperEngineXBridge] 找到 wallpaper-wgpu: Bundle.main.url")
            return url
        }

        // 2. Contents/Resources/wallpaper-wgpu
        let bundleResources = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/wallpaper-wgpu")
        if FileManager.default.fileExists(atPath: bundleResources.path) {
            print("[WallpaperEngineXBridge] 找到 wallpaper-wgpu: Contents/Resources")
            return bundleResources
        } else {
            print("[WallpaperEngineXBridge] 未找到: \(bundleResources.path)")
        }

        // 3. Contents/Resources/Resources/wallpaper-wgpu（folder reference 嵌套）
        let nestedResources = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Resources/wallpaper-wgpu")
        if FileManager.default.fileExists(atPath: nestedResources.path) {
            print("[WallpaperEngineXBridge] 找到 wallpaper-wgpu: Resources/Resources")
            return nestedResources
        } else {
            print("[WallpaperEngineXBridge] 未找到: \(nestedResources.path)")
        }

        // 4. resourceURL
        if let resourceURL = Bundle.main.resourceURL {
            let resourcePath = resourceURL.appendingPathComponent("wallpaper-wgpu")
            if FileManager.default.fileExists(atPath: resourcePath.path) {
                print("[WallpaperEngineXBridge] 找到 wallpaper-wgpu: resourceURL")
                return resourcePath
            } else {
                print("[WallpaperEngineXBridge] 未找到: \(resourcePath.path)")
            }
        }

        // 5. bundle 同级目录（开发/调试）
        let siblingPath = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("wallpaper-wgpu")
        if FileManager.default.fileExists(atPath: siblingPath.path) {
            print("[WallpaperEngineXBridge] 找到 wallpaper-wgpu: bundle 同级")
            return siblingPath
        } else {
            print("[WallpaperEngineXBridge] 未找到: \(siblingPath.path)")
        }

        // 6. 项目开发路径
        let projectPaths = [
            ("/Volumes/mac/CodeLibrary/Claude/WallHaven/wallpaper-wgpu", "项目根目录"),
            ("/Volumes/mac/CodeLibrary/Claude/WallHaven/Resources/wallpaper-wgpu", "项目 Resources")
        ]
        for (path, label) in projectPaths {
            if FileManager.default.fileExists(atPath: path) {
                print("[WallpaperEngineXBridge] 找到 wallpaper-wgpu: \(label)")
                return URL(fileURLWithPath: path)
            } else {
                print("[WallpaperEngineXBridge] 未找到: \(path) (\(label))")
            }
        }

        print("[WallpaperEngineXBridge] ❌ wallpaper-wgpu 在所有路径中均未找到")
        return nil
    }

    /// 解析 `wallpaperengine-cli` 可执行文件路径（web 壁纸 daemon）
    nonisolated static func resolvedLegacyCLIExecutableURL() -> URL? {
        if let running = RendererComponentStore.runningWebExecutableURL() { return running }
        if let updated = RendererComponentStore.executableURL(.web) { return updated }
        for candidate in WaifuXHostBundle.resourceCandidates(named: "wallpaperengine-cli")
        where FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        // 1. Bundle 内（folder reference 场景）
        if let url = Bundle.main.url(forResource: "wallpaperengine-cli", withExtension: nil) {
            print("[WallpaperEngineXBridge] 找到 wallpaperengine-cli: Bundle.main.url")
            return url
        }

        // 2. Contents/Resources/wallpaperengine-cli
        let bundleResources = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/wallpaperengine-cli")
        if FileManager.default.fileExists(atPath: bundleResources.path) {
            print("[WallpaperEngineXBridge] 找到 wallpaperengine-cli: Contents/Resources")
            return bundleResources
        } else {
            print("[WallpaperEngineXBridge] 未找到: \(bundleResources.path)")
        }

        // 3. Contents/Resources/Resources/wallpaperengine-cli（folder reference 嵌套）
        // 与 resolvedCLIExecutableURL() 对齐：Xcode folder reference 实际会把 Resources/
        // 整目录复制到 .app/Contents/Resources/Resources/，少了这一级会导致用户机器找不到二进制。
        let nestedResources = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Resources/wallpaperengine-cli")
        if FileManager.default.fileExists(atPath: nestedResources.path) {
            print("[WallpaperEngineXBridge] 找到 wallpaperengine-cli: Resources/Resources")
            return nestedResources
        } else {
            print("[WallpaperEngineXBridge] 未找到: \(nestedResources.path)")
        }

        // 4. resourceURL
        if let resourceURL = Bundle.main.resourceURL {
            let resourcePath = resourceURL.appendingPathComponent("wallpaperengine-cli")
            if FileManager.default.fileExists(atPath: resourcePath.path) {
                print("[WallpaperEngineXBridge] 找到 wallpaperengine-cli: resourceURL")
                return resourcePath
            } else {
                print("[WallpaperEngineXBridge] 未找到: \(resourcePath.path)")
            }
        }

        // 5. bundle 同级目录（开发/调试）
        let siblingPath = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("wallpaperengine-cli")
        if FileManager.default.fileExists(atPath: siblingPath.path) {
            print("[WallpaperEngineXBridge] 找到 wallpaperengine-cli: bundle 同级")
            return siblingPath
        } else {
            print("[WallpaperEngineXBridge] 未找到: \(siblingPath.path)")
        }

        // 6. 项目开发路径
        let projectPaths = [
            "/Volumes/mac/CodeLibrary/Claude/WallHaven/wallpaperengine-cli",
            "/Volumes/mac/CodeLibrary/Claude/WallHaven/Resources/wallpaperengine-cli"
        ]
        for path in projectPaths {
            if FileManager.default.fileExists(atPath: path) {
                print("[WallpaperEngineXBridge] 找到 wallpaperengine-cli: \(path)")
                return URL(fileURLWithPath: path)
            } else {
                print("[WallpaperEngineXBridge] 未找到: \(path)")
            }
        }

        print("[WallpaperEngineXBridge] ❌ wallpaperengine-cli 在所有路径中均未找到")
        return nil
    }

    // MARK: - Renderer 窗口可见性守护

    /// 新启动 renderer 的延迟可见性守护任务（key = pid）
    private var rendererWindowGuardTasks: [pid_t: Task<Void, Never>] = [:]
    /// Space 切换动画落定后的延迟可见性复查
    private var pendingSpaceReassertWorkItem: DispatchWorkItem?

    /// 经可执行文件身份校验的 Web daemon PID，避免 PID 复用时误操作无关进程。
    private static func activeWebDaemonPID() -> pid_t? {
        guard let cli = resolvedLegacyCLIExecutableURL(),
              let identity = OwnedDaemonPIDFile.identity(
                  at: URL(fileURLWithPath: "/tmp/wallpaperengine-cli.pid"),
                  expectedExecutables: [cli]
              ),
              identity.stillMatches() else {
            return nil
        }
        return identity.pid
    }

    /// wallpaper-wgpu 的窗口由二进制进程自管（层级、Stationary/CanJoinAllSpaces
    /// 标签都在进程内设置）。macOS 27 的新 WindowManager 下，该窗口启动后可能
    /// 落在非当前 Space（CGWindowList 中不在 onscreen 列表）：进程渲染正常，
    /// 但桌面只能看到静态底图，表现为「动态层被静态层盖住」。host 侧检测到后
    /// 通过 AX AXRaise 把窗口拉回当前 Space。
    ///
    /// - Returns: true = 无需处理或已拉回；false = 窗口尚未创建/无 AX 权限
    @discardableResult
    private static func raiseRendererProcessWindowsIfNeeded(pid: pid_t) -> Bool {
        // 27.2 的桌面层会把窗口留在别的 Space，而 AppKit 自己仍报 isVisible。
        // 这里把「不在 onscreen 列表」的原始窗口快照留下，AXRaise 之后再读一次，
        // 才能区分：AX 没权限 / 窗口还没创建 / raise 了但 WindowServer 没把它带回当前 Space。
        let before = desktopWindows(ownedBy: pid)
        let onscreenBefore = before.contains { $0.onScreen }
        guard !onscreenBefore else { return true }

        let snapshot = before
            .map { "id=\($0.windowID) layer=\($0.layer) alpha=\($0.alpha) onScreen=\($0.onScreen) \($0.bounds)" }
            .joined(separator: " | ")
        AppLogger.error(.wallpaper, "Renderer window absent from current Space", metadata: [
            "pid": pid,
            "axTrusted": AXIsProcessTrusted(),
            "windowCount": before.count,
            "windows": snapshot.isEmpty ? "none" : snapshot
        ])

        guard AXIsProcessTrusted() else { return false }
        let appEl = AXUIElementCreateApplication(pid)
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement], !windows.isEmpty else {
            AppLogger.error(.wallpaper, "Renderer window AXRaise unavailable", metadata: [
                "pid": pid,
                "axWindowCount": 0
            ])
            return false
        }
        var raised = 0
        for window in windows where AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success {
            raised += 1
        }
        let after = desktopWindows(ownedBy: pid)
        let onscreenAfter = after.contains { $0.onScreen }
        AppLogger.error(.wallpaper, "Renderer window AXRaise result", metadata: [
            "pid": pid,
            "axWindowCount": windows.count,
            "raised": raised,
            "onscreenAfter": onscreenAfter
        ])
        if raised > 0 {
            print("[WallpaperEngineXBridge] 🪟 已将离屏的渲染器窗口拉回当前 Space (pid=\(pid) onscreenAfter=\(onscreenAfter))")
        }
        return onscreenAfter
    }

    private struct DesktopWindowSnapshot {
        let windowID: Int
        let layer: Int
        let alpha: Double
        let onScreen: Bool
        let bounds: CGRect

        // CGWindow、CGDisplayBounds 和 AX 都用全局左上角坐标。仅容忍缩放后的点数取整。
        static func fits(_ frame: CGRect, display: CGRect) -> Bool {
            !frame.isEmpty && !display.isEmpty && !frame.isInfinite && !display.isInfinite
                && abs(frame.minX - display.minX) <= 2 && abs(frame.minY - display.minY) <= 2
                && abs(frame.maxX - display.maxX) <= 2 && abs(frame.maxY - display.maxY) <= 2
        }

        static func missingDisplays(_ displays: [String: CGRect], windows: [Self], layer: Int) -> [String: CGRect] {
            displays.filter { _, display in
                !windows.contains { $0.onScreen && $0.alpha > 0 && $0.layer == layer && fits($0.bounds, display: display) }
            }
        }
    }

    /// CGWindowList 里该进程的全部顶层窗口。optionAll 才能看到不在当前 Space 的窗口；
    /// optionOnScreenOnly 在 27.2 上会把「AppKit 认为可见、WindowServer 不合成」的窗口直接漏掉。
    private static func desktopWindows(ownedBy pid: pid_t) -> [DesktopWindowSnapshot] {
        desktopWindowSnapshot(ownedBy: pid) ?? []
    }

    /// nil = 窗口列表不可读；空数组 = 系统列表正常，但该进程没有任何窗口。
    private static func desktopWindowSnapshot(ownedBy pid: pid_t) -> [DesktopWindowSnapshot]? {
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]],
              !list.isEmpty else { return nil }
        return list.compactMap { window in
            guard window[kCGWindowOwnerPID as String] as? Int == Int(pid) else { return nil }
            let bounds = window[kCGWindowBounds as String] as? [String: Any] ?? [:]
            return DesktopWindowSnapshot(
                windowID: window[kCGWindowNumber as String] as? Int ?? 0,
                layer: window[kCGWindowLayer as String] as? Int ?? 0,
                alpha: window[kCGWindowAlpha as String] as? Double ?? -1,
                onScreen: window[kCGWindowIsOnscreen as String] as? Bool ?? false,
                bounds: CGRect(dictionaryRepresentation: bounds as CFDictionary) ?? .null
            )
        }
    }

    private static func accessibilityFrame(_ window: AXUIElement) -> CGRect? {
        func attribute(_ name: String, type: AXValueType) -> AXValue? {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, name as CFString, &raw) == .success,
                  let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
            let value = raw as! AXValue
            return AXValueGetType(value) == type ? value : nil
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let position = attribute(kAXPositionAttribute, type: .cgPoint),
              let dimensions = attribute(kAXSizeAttribute, type: .cgSize),
              AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(dimensions, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// Web 共用 daemon。只补救仍由当前请求管理、能唯一对应到离屏窗口的显示器。
    private func reassertWebWindows(pid: pid_t) {
        guard BackgroundRuntimeRole.isHelper, !BackgroundRuntimeRole.isIsolatedTest,
              !isTerminating, !isDisplayAsleep, !Task.isCancelled, isControllingExternalEngine,
              !VideoWallpaperManager.shared.isScreenLocked else { return }
        var displays: [String: CGRect] = [:]
        for screen in NSScreen.screens {
            let id = screen.wallpaperScreenIdentifier
            guard let state = renderState(for: screen), state.renderKind == .web,
                  WallpaperScreenIdentity.fingerprintsMatch(state.screenFingerprint, screen.wallpaperScreenFingerprint),
                  !sceneHandoffInFlightScreenIDs.contains(id), activeDesktopSamples[id] == nil,
                  let owner = webCrossTypeRequests[id],
                  WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(owner, screenID: id),
                  let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let bounds = CGDisplayBounds(number.uint32Value)
            if !bounds.isEmpty { displays[id] = bounds }
        }
        guard !displays.isEmpty else { return }
        let layer = Int(CGWindowLevelForKey(isImmersionModeActive ? .screenSaverWindow : .desktopWindow))
        let before = Self.desktopWindows(ownedBy: pid)
        let missing = DesktopWindowSnapshot.missingDisplays(displays, windows: before, layer: layer)
        guard !missing.isEmpty else { return }
        let trusted = AXIsProcessTrusted()
        AppLogger.warn(.wallpaper, "Web 壁纸窗口未出现在当前空间", metadata: [
            "pid": pid, "screens": missing.keys.sorted().joined(separator: ","), "axTrusted": trusted
        ])
        // 无授权、列表不可用或窗口归属不明时，由 daemon 自身的 Space 通知处理。
        guard trusted, !before.isEmpty, Self.activeWebDaemonPID() == pid else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw) == .success,
              let windows = raw as? [AXUIElement] else { return }
        let frames = windows.compactMap { window in Self.accessibilityFrame(window).map { (window, $0) } }
        var raised = 0
        for (_, display) in missing {
            let candidates = before.filter { DesktopWindowSnapshot.fits($0.bounds, display: display) }
            let matches = frames.filter { DesktopWindowSnapshot.fits($0.1, display: display) }
            guard candidates.count == 1, let candidate = candidates.first, !candidate.onScreen,
                  candidate.layer == layer, candidate.alpha > 0,
                  matches.count == 1, let window = matches.first?.0 else { continue }
            if AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success { raised += 1 }
        }
        let remaining = DesktopWindowSnapshot.missingDisplays(missing, windows: Self.desktopWindows(ownedBy: pid), layer: layer)
        AppLogger.debug(.wallpaper, "Web 壁纸窗口恢复复查", metadata: [
            "pid": pid, "raised": raised, "remaining": remaining.keys.sorted().joined(separator: ",")
        ])
    }

    /// 指定进程是否有至少一个窗口位于当前 Space
    private static func rendererProcessHasOnscreenWindow(pid: pid_t) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return true
        }
        return list.contains { $0[kCGWindowOwnerPID as String] as? Int == Int(pid) }
    }

    /// 对当前管理的全部外部渲染进程（Scene 的 wallpaper-wgpu 与 Web 的 wallpaperengine-cli）执行可见性守护。
    /// Space 切换、唤醒重建、热切换成功后调用；幂等（已可见时不动作）。
    func reassertRendererWindowsOnCurrentSpace() {
        guard BackgroundRuntimeRole.isHelper else { return }

        guard isControllingExternalEngine else { return }
        let screenCount = NSScreen.screens.count
        // com.apple.spaces spans-displays：true = 各屏共享 Space，false = 每块显示器独立 Space。
        // 27.2 公开的多屏桌面层回归集中在后者，所以只在窗口确实不在当前 Space 时记下这个开关。
        let separateSpaces = WaifuXPreferences.shared.bool(forKey: "spans-displays") == false
        for info in screenProcesses.values {
            guard activeDesktopSamples[info.screenID] != info.pid else { continue }
            let visible = Self.rendererProcessHasOnscreenWindow(pid: info.pid)
            if !visible {
                AppLogger.error(.wallpaper, "Renderer reassert on space change", metadata: [
                    "role": "scene",
                    "pid": info.pid,
                    "screenID": info.screenID,
                    "screenCount": screenCount,
                    "displaysHaveSeparateSpaces": separateSpaces,
                    "onscreen": visible
                ])
            }
            Self.raiseRendererProcessWindowsIfNeeded(pid: info.pid)
        }

        if !webRenderScreenIDs.isEmpty, let daemonPID = Self.activeWebDaemonPID() {
            reassertWebWindows(pid: daemonPID)
        }
    }

    /// Web daemon 启动/切换后的延迟可见性守护（与 Scene 同策略，覆盖 macOS 27 首帧落错 Space）。
    private func scheduleWebDaemonWindowVisibilityGuard(pid: pid_t) {
        rendererWindowGuardTasks[pid]?.cancel()
        let task = Task { @MainActor [weak self] in
            for delayNanoseconds in [1_000_000_000, 2_000_000_000, 5_000_000_000] {
                try? await Task.sleep(nanoseconds: UInt64(delayNanoseconds))
                if Task.isCancelled { return }
                guard let self else { return }
                guard !self.webRenderScreenIDs.isEmpty, Self.activeWebDaemonPID() == pid else { break }
                self.reassertWebWindows(pid: pid)
            }
            self?.rendererWindowGuardTasks.removeValue(forKey: pid)
        }
        rendererWindowGuardTasks[pid] = task
    }

    /// 新进程启动后的延迟守护：窗口创建是异步的（wgpu 初始化通常 1~3s），
    /// 分三拍检查，覆盖慢设备；进程被替换或取消时自动停止。
    private func scheduleRendererWindowVisibilityGuard(pid: pid_t, screenID: String) {
        rendererWindowGuardTasks[pid]?.cancel()
        let task = Task { @MainActor [weak self] in
            for delayNanoseconds in [1_000_000_000, 2_000_000_000, 5_000_000_000] {
                try? await Task.sleep(nanoseconds: UInt64(delayNanoseconds))
                if Task.isCancelled { return }
                guard let self else { return }
                // 该 pid 已不再是此屏的活跃进程（被热切换/重启替换）就停止
                guard self.screenProcesses[screenID]?.pid == pid else { return }
                guard self.activeDesktopSamples[screenID] != pid else { continue }
                guard !Self.rendererProcessHasOnscreenWindow(pid: pid) else { continue }
                Self.raiseRendererProcessWindowsIfNeeded(pid: pid)
            }
            self?.rendererWindowGuardTasks.removeValue(forKey: pid)
        }
        rendererWindowGuardTasks[pid] = task
    }

    /// 合并用户属性 JSON 与场景配置覆盖（__-prefixed system keys）
    /// 场景配置覆盖由 SceneConfigOverrideService 管理，两者合并为单一 JSON 传给 --user-properties
    private static func mergeSceneConfigOverrides(_ userProperties: String?, wallpaperPath: String) -> String? {
        SceneConfigOverrideService.mergedPropertiesJSON(
            userPropertiesJSON: userProperties,
            for: wallpaperPath
        )
    }

    // MARK: - 烘焙静态资源同步

    /// 壁纸路径的缓存 key，用于记录最近一次使用的烘焙静态资源路径。
    private static func bakedStaticCacheKey(for path: String) -> String {
        "baked_static_" + SceneOfflineBakeService.stableOrphanCacheItemID(contentRootPath: path)
    }

    private func desktopSlot(for path: String, preview: Bool, fileExtension: String) -> URL {
        let key = Self.bakedStaticCacheKey(for: path) + (preview ? "_preview" : "")
        let slot = 1 - desktopSlots[key, default: 0]
        desktopSlots[key] = slot
        let cacheDir = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Caches/com.waifux.wallpaperengine/baked-static-wallpapers")
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        return cacheDir.appendingPathComponent("\(key)_s\(slot)").appendingPathExtension(fileExtension.isEmpty ? "jpg" : fileExtension)
    }

    /// 后台同步已有 scene 烘焙封面。
    /// 封面读不到就不更新；没有抽帧 poster 时保持当前系统背板，避免回写上一张壁纸。
    private func scheduleBakedCoverSync(
        path: String,
        targetScreens: [NSScreen]
    ) {
        // 每次设壁纸都先作废上一轮异步同步；动态锁屏接管后绝不能让旧任务回写桌面。
        bakedStaticUpdateGeneration &+= 1
        let generation = bakedStaticUpdateGeneration

        guard !targetScreens.isEmpty else {
            print("[WallpaperEngineXBridge] ⚠️ 无可用目标屏幕，跳过烘焙静态资源同步")
            return
        }

        if #available(macOS 26.0, *),
           VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection {
            print("[WallpaperEngineXBridge] 🔒 动态锁屏已接管，跳过 Scene 烘焙封面的桌面同步")
            return
        }

        let owners = targetScreens.reduce(into: [String: UInt64]()) { owners, screen in
            let id = screen.wallpaperScreenIdentifier
            owners[id] = WallpaperCrossTypeTransitionCoordinator.shared.generation(for: id)
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.bakedStaticUpdateGeneration == generation else { return }
            guard self.lastWallpaperPath == path || self.screenRenderStates.values.contains(where: { $0.path == path }) else {
                return
            }

            guard let existing = await self.existingBakedCoverURL(forScenePath: path) else {
                print("[WallpaperEngineXBridge] Scene 烘焙封面读取不到，不更新系统桌面/锁屏")
                return
            }
            let remaining = targetScreens.filter { screen in
                let id = screen.wallpaperScreenIdentifier
                return self.currentWallpaperPath(for: screen) == path
                    && owners[id] == WallpaperCrossTypeTransitionCoordinator.shared.generation(for: id)
            }
            guard !remaining.isEmpty else { return }
            if self.applyBakedStaticImage(
                existing,
                for: path,
                targetScreens: remaining,
                updateGeneration: generation
            ) != nil {
                print("[WallpaperEngineXBridge] ✅ 已使用烘焙静态资源: \(existing.lastPathComponent)")
            }
        }
    }

    /// 在外部 renderer 启动前同步写入已有的高清烘焙封面。没有可用 poster 时不阻塞
    /// Scene/Web 的实时渲染，后续仍由异步抽帧完成通知接管。
    /// - Returns: 已写入系统桌面的图片 URL；宿主可用它在显示渲染器前等待系统生效。
    @discardableResult
    private func commitExistingBakedCoverBeforeRendererStart(
        path: String,
        targetScreens: [NSScreen]
    ) async -> URL? {
        guard !targetScreens.isEmpty else { return nil }
        guard let existing = await existingBakedCoverURL(forScenePath: path) else {
            return nil
        }
        // 暗场封面（例如抽帧抽到渐入黑帧）宁可继续用当前系统桌面，也不要把桌面刷黑。
        if let luma = scenePosterMeanLuma(existing), luma < Self.minimumDesktopPosterLuma {
            print("[WallpaperEngineXBridge] ⚠️ renderer 启动前烘焙封面过暗 (meanLuma=\(String(format: "%.1f", luma)))，跳过桌面写入")
            return nil
        }
        if let applied = applyBakedStaticImage(
            existing,
            for: path,
            targetScreens: targetScreens,
            updateGeneration: nil
        ) {
            print("[WallpaperEngineXBridge] ✅ renderer 启动前已提交烘焙静态底图: \(existing.lastPathComponent)")
            return applied
        }
        return nil
    }

    /// 读取已有烘焙静态资源。Scene 只有在存在真实烘焙产物时才使用通用
    /// `scene_bake_*` 封面；关闭自动烘焙后的按屏静帧由 companion poster 路径处理。
    /// Web 的在线截图仍使用通用稳定封面。
    private func existingBakedCoverURL(forScenePath path: String) async -> URL? {
        let contentRoot = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: URL(fileURLWithPath: path))
        let record = MediaLibraryService.shared.downloadRecord(forLocalFilePath: contentRoot.path)
            ?? MediaLibraryService.shared.downloadedItems.first { record in
                record.hasSameLocalContent(as: contentRoot)
                    || WorkshopService.resolveWallpaperEngineProjectRoot(
                        startingAt: URL(fileURLWithPath: record.localFilePath)
                    ).path == contentRoot.path
            }

        if let itemID = record?.item.id,
           let artifact = SceneOfflineBakeService.usableCurrentArtifact(from: record) {
            let bakedVideoURL = URL(fileURLWithPath: artifact.videoPath)
            return await ensureSceneBakePosterAndNotify(itemID: itemID, videoURL: bakedVideoURL)
        }

        if let itemID = record?.item.id {
            return VideoThumbnailCache.shared.cachedSceneBakePosterFileURLIfExists(itemID: itemID)
        }
        return nil
    }

    /// 把已有烘焙封面设为系统桌面壁纸。
    /// 只返回提交路径。真正可用须等待逐屏读回确认。
    private func applyBakedStaticImage(
        _ imageURL: URL,
        for path: String,
        targetScreens: [NSScreen],
        updateGeneration: UInt64?,
        isCurrent: @escaping @MainActor (NSScreen) -> Bool = { _ in true }
    ) -> URL? {
        guard !targetScreens.isEmpty, !isTerminating, !Task.isCancelled,
              targetScreens.allSatisfy({ isCurrent($0) }) else { return nil }
        if let updateGeneration, bakedStaticUpdateGeneration != updateGeneration {
            return nil
        }
        guard FileManager.default.fileExists(atPath: imageURL.path) else { return nil }

        if #available(macOS 26.0, *), VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection {
            print("[WallpaperEngineXBridge] 🔒 动态锁屏已启用，跳过烘焙封面的系统桌面写入")
            return nil
        }

        let cacheKey = Self.bakedStaticCacheKey(for: path)
        WaifuXPreferences.shared.set(imageURL.path, forKey: cacheKey)

        // 系统壁纸同步关闭时：动态 scene 仍由 wgpu 渲染，但不得写系统桌面静态图。
        guard VideoWallpaperManager.shared.isSystemWallpaperSyncEnabled else {
            print("[WallpaperEngineXBridge] 🧊 系统壁纸同步已关闭，跳过烘焙封面写入")
            return nil
        }

        let slotURL = desktopSlot(for: path, preview: false, fileExtension: imageURL.pathExtension)
        let applyURL: URL
        do {
            try Data(contentsOf: imageURL, options: .mappedIfSafe).write(to: slotURL, options: .atomic)
            applyURL = slotURL
        } catch {
            applyURL = imageURL
            print("[WallpaperEngineXBridge] ⚠️ 复制烘焙封面到交替路径失败，改用原路径: \(error.localizedDescription)")
        }
        return submitDesktopCover(applyURL, targetScreens: targetScreens) { [weak self] screen in
            guard let self, !self.isTerminating, isCurrent(screen) else { return false }
            return updateGeneration.map { $0 == self.bakedStaticUpdateGeneration } ?? true
        }
    }

    private func submitDesktopCover(_ applyURL: URL, targetScreens: [NSScreen],
                                    isCurrent: @escaping @MainActor (NSScreen) -> Bool) -> URL? {
        let fillOptions: [NSWorkspace.DesktopImageOptionKey: Any] = [
            .imageScaling: NSNumber(value: NSImageScaling.scaleProportionallyUpOrDown.rawValue),
            .allowClipping: true
        ]
        var submitted = 0
        for screen in targetScreens {
            do {
                try NSWorkspace.shared.setDesktopImageURLForAllSpaces(applyURL, for: screen, options: fillOptions) {
                    isCurrent(screen)
                }
                DesktopWallpaperSyncManager.shared.registerWallpaperSet(applyURL, for: screen, options: fillOptions)
                submitted += 1
            } catch {
                AppLogger.error(.wallpaper, "设置烘焙封面系统壁纸失败", metadata: [
                    "screen": screen.localizedName,
                    "source": applyURL.lastPathComponent,
                    "error": error.localizedDescription
                ])
                print("[WallpaperEngineXBridge] ⚠️ 设置静态壁纸失败 (screen: \(screen.localizedName)): \(error.localizedDescription)")
            }
        }
        return submitted == targetScreens.count ? applyURL : nil
    }

    /// 读取图片平均亮度（0~255）。用于拒绝把「首帧还是黑的」poster 写成桌面底图：
    /// 渲染器抓帧可能落在场景渐入的暗场（实测某壁纸首帧 meanLuma≈2.8），
    /// 写到桌面就是先黑屏再出渲染器，比直接切过去更糟。
    private func scenePosterMeanLuma(_ url: URL) -> Double? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 160,
            kCGImageSourceShouldCacheImmediately: false
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary),
              image.width > 0, image.height > 0 else { return nil }
        let width = image.width
        let height = image.height
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        let didRender = pixels.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                          | CGBitmapInfo.byteOrder32Big.rawValue
                  ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard didRender else { return nil }
        var lumaTotal = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            lumaTotal += 0.299 * Double(pixels[index])
                + 0.587 * Double(pixels[index + 1])
                + 0.114 * Double(pixels[index + 2])
        }
        return lumaTotal / Double(width * height)
    }

    /// 桌面底图最低可接受亮度。低于这个值的 poster 视为「渐入黑场帧」，不写桌面。
    private static let minimumDesktopPosterLuma: Double = 6

    // MARK: - 辅助方法

    private func activeTargetScreens() -> [NSScreen] {
        if targetScreenIDs.isEmpty && targetScreenFingerprints.isEmpty {
            return NSScreen.screens
        }
        relinkTargetScreens()
        return NSScreen.screens.filter { screen in
            targetScreenIDs.contains(screen.wallpaperScreenIdentifier) ||
            targetScreenFingerprints.contains(screen.wallpaperScreenFingerprint)
        }
    }

    // MARK: - System Wake Recovery

    private var activeSleepRendererScreenIDs: Set<String> {
        let webScreenIDs = Self.isLegacyDaemonRunning ? webRenderScreenIDs : []
        return Set(screenProcesses.keys).union(webScreenIDs)
    }

    private func handleDisplaySleep() {
        if !isDisplayAsleep {
            sleepScreenFingerprints = Set(NSScreen.screens.map(\.wallpaperScreenFingerprint))
        }
        isDisplayAsleep = true
        // 开盖时可能先短暂唤醒显示器，再次息屏，最后才真正唤醒系统。
        // 被取消的 Scene 交接会异步清理运行态；下一次 wake 必须仍能找回原始意图。
        let interruptedRecovery = wakeRecoveryTask != nil
        cancelWakeRecovery(preservePendingRequests: true)
        if interruptedRecovery {
            AppLogger.error(.wallpaper, "WallpaperEngineX wake recovery interrupted by sleep", metadata: [
                "pendingRequests": wakeRecoveryRequests.count,
                "generation": wakeRecoveryGeneration
            ])
        }
        pauseForDisplaySleepIfNeeded()
    }

    private func cancelWakeRecovery(preservePendingRequests: Bool = false) {
        wakeRecoveryGeneration &+= 1
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil
        wakeRecoveryRequests = WallpaperWakeTopologyPolicy.requestsAfterCancellation(
            wakeRecoveryRequests, completed: completedWakeRecoveryRequests,
            preservePending: preservePendingRequests
        )
        completedWakeRecoveryRequests.removeAll()
    }

    private func invalidateWakeRecovery(on screens: [NSScreen]) {
        invalidateWakeRecovery(
            screenIDs: Set(screens.map(\.wallpaperScreenIdentifier)),
            fingerprints: Set(screens.map(\.wallpaperScreenFingerprint))
        )
    }

    private func invalidateWakeRecovery(screenIDs: Set<String>, fingerprints: Set<String> = []) {
        let resolvedFingerprints = fingerprints.union(NSScreen.screens.filter {
            screenIDs.contains($0.wallpaperScreenIdentifier)
        }.map(\.wallpaperScreenFingerprint)).union(screenRenderStates.values.filter {
            screenIDs.contains($0.screenID)
        }.map(\.screenFingerprint))
        let invalidated = wakeRecoveryRequests.values.filter { request in
            screenIDs.contains(request.state.screenID) || resolvedFingerprints.contains { fingerprint in
                WallpaperScreenIdentity.fingerprintsMatch(fingerprint, request.state.screenFingerprint)
            }
        }.map(\.id)
        for id in invalidated {
            wakeRecoveryRequests.removeValue(forKey: id)
            completedWakeRecoveryRequests.remove(id)
        }
    }

    /// 只按唯一物理指纹重取，绝不以可能被复用的 NSScreenNumber 回退匹配另一块屏。
    private func liveScreenForWakeRecovery(_ state: ScreenRenderState) -> NSScreen? {
        let matches = NSScreen.screens.filter {
            WallpaperScreenIdentity.fingerprintsMatch($0.wallpaperScreenFingerprint, state.screenFingerprint)
        }
        guard matches.count == 1, let screen = matches.first,
              screen.frame.width >= 1, screen.frame.height >= 1 else { return nil }
        return screen
    }

    private func waitForStableWakeTopology(expected: Set<String>, generation: UInt64) async -> Bool {
        var gate = WallpaperWakeTopologyPolicy.Gate()
        for sample in 0..<WallpaperWakeTopologyPolicy.maximumSamples {
            guard !Task.isCancelled, !isTerminating, !isDisplayAsleep,
                  wakeRecoveryGeneration == generation else { return false }
            let screens = NSScreen.screens
            let signature = screens.map { screen in
                let s = ScreenConfigurationSignature(screen: screen)
                return "\(screen.wallpaperScreenFingerprint):\(s.screenID):\(s.originX):\(s.originY):\(s.width):\(s.height):\(s.scale)"
            }.sorted().joined(separator: "|")
            gate.observe(signature: signature, valid: !screens.isEmpty && screens.allSatisfy {
                $0.frame.width >= 1 && $0.frame.height >= 1
            })
            let allExpectedPresent = expected.allSatisfy { fingerprint in
                screens.filter {
                    WallpaperScreenIdentity.fingerprintsMatch($0.wallpaperScreenFingerprint, fingerprint)
                }.count == 1
            }
            // 拔掉的物理屏不应永久阻塞在线屏，但枚举中暂少屏必须先用完整预算等回归。
            if gate.canStart(allExpectedPresent: allExpectedPresent, sample: sample) {
                return true
            }
            if sample < WallpaperWakeTopologyPolicy.maximumSamples - 1 {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return false }
            }
        }
        return false
    }

    /// 不复用全局手动暂停状态；只给当时正在播放的屏幕增加息屏暂停。
    private func pauseForDisplaySleepIfNeeded() {
        guard isDisplayAsleep,
              DynamicWallpaperAutoPauseManager.shared.displaySleepPolicy == .pause,
              isControllingExternalEngine else { return }

        // 先取快照：逐屏 pause 后 isExternalPaused 可能变为 true。
        let managedScreenIDs = activeSleepRendererScreenIDs
        let screensToPause = managedScreenIDs.filter { !isPaused(screenID: $0) }
        displaySleepPausedScreenIDs.formUnion(screensToPause)
        // Web 的 set 会新建 WKWebView；即使本地暂停标记已存在，也要向新实例重发 pause。
        for screenID in managedScreenIDs {
            pauseWallpaper(for: screenID, reason: "display-sleep")
        }
        if !screensToPause.isEmpty {
            AppLogger.info(.wallpaper, "WE renderers paused for display sleep", metadata: [
                "screens": screensToPause.sorted().joined(separator: ",")
            ])
        }
    }

    /// renderer 可能已在唤醒流程中换代，因此对当前屏重施原有暂停，
    /// 再仅恢复息屏时由本逻辑新增暂停的屏幕。
    private func restoreDisplaySleepPausesAfterWake() {
        guard !isDisplayAsleep else { return }
        guard isControllingExternalEngine else {
            displaySleepPausedScreenIDs.removeAll()
            return
        }
        let managedScreenIDs = activeSleepRendererScreenIDs
        let screensToResume = displaySleepPausedScreenIDs.intersection(managedScreenIDs)
        let screensToKeepPaused = perScreenPausedScreenIDs
            .subtracting(displaySleepPausedScreenIDs)
            .intersection(managedScreenIDs)

        for screenID in screensToResume {
            resumeWallpaper(for: screenID)
        }
        displaySleepPausedScreenIDs.removeAll()
        for screenID in screensToKeepPaused {
            pauseWallpaper(for: screenID, reason: "preserved-pause-after-wake")
        }
        if !screensToResume.isEmpty {
            AppLogger.info(.wallpaper, "WE renderers resumed after display wake", metadata: [
                "screens": screensToResume.sorted().joined(separator: ",")
            ])
        }
    }

    /// scene 进程和 Web daemon 在长睡眠后都可能仍存活，但其图形上下文已经失效。
    /// 因此不把“PID 还在”当成健康信号；在显示器恢复稳定后按屏重新创建运行时。
    private func scheduleWakeRecovery(reason: String) {
        // didWake / screensDidWake 属于同一轮唤醒。已经开始的首帧等待不能被
        // 后到的通知 cancel，否则 defer 会杀掉新 renderer 并只留下静态过渡图。
        // 真正的再次睡眠由 handleDisplaySleep 取消执行并保留未完成请求。
        guard wakeRecoveryTask == nil else {
            AppLogger.info(.wallpaper, "WallpaperEngineX duplicate wake coalesced", metadata: [
                "reason": reason, "generation": wakeRecoveryGeneration
            ])
            return
        }
        let hasManagedState = isControllingExternalEngine
            || !screenRenderStates.isEmpty
            || !screenProcesses.isEmpty
            || !wakeRecoveryRequests.isEmpty
        guard hasManagedState else {
            displaySleepPausedScreenIDs.removeAll()
            return
        }

        // 后续 wake 通知合并未完成的原始意图；失败收尾可能已移除运行态，不能因此丢掉补恢复。
        var statesByFingerprint: [String: ScreenRenderState] = [:]
        for request in wakeRecoveryRequests.values where !completedWakeRecoveryRequests.contains(request.id) {
            statesByFingerprint[request.state.screenFingerprint] = request.state
        }
        for state in screenRenderStates.values {
            statesByFingerprint[state.screenFingerprint] = state
        }
        cancelWakeRecovery()
        let generation = wakeRecoveryGeneration
        for state in statesByFingerprint.values {
            let request = WakeRecoveryRequest(id: UUID(), state: state)
            wakeRecoveryRequests[request.id] = request
        }
        let expectedFingerprints = sleepScreenFingerprints.isEmpty
            ? Set(statesByFingerprint.keys) : sleepScreenFingerprints
        screenChangeRestartWorkItem?.cancel()
        screenChangeRestartWorkItem = nil
        wakeRecoveryTask = Task { @MainActor [weak self] in
            do {
                // 给 WindowServer、Metal 和 daemon 初始恢复时间；同轮 wake
                // 通知共用此任务，后续每屏启动前仍须通过稳定拓扑门控。
                try await Task.sleep(for: .milliseconds(650))
            } catch {
                return
            }

            guard let self, !Task.isCancelled,
                  self.wakeRecoveryGeneration == generation else {
                return
            }
            // 息屏期间可能恰好在切换壁纸。等设置事务结束再重建，
            // 否则 rebuild 的 isSettingWallpaper 闸门会直接跳过恢复。
            for _ in 0..<120 {
                guard self.isSettingWallpaper else { break }
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled,
                      self.wakeRecoveryGeneration == generation else { return }
            }
            if self.isSettingWallpaper {
                self.restoreDisplaySleepPausesAfterWake()
                self.wakeRecoveryRequests.removeAll()
                self.completedWakeRecoveryRequests.removeAll()
                self.sleepScreenFingerprints.removeAll()
                self.wakeRecoveryTask = nil
                // 恢复窗口期间被拦下的屏幕变化必须补处理，否则热插拔会丢失。
                self.handleScreenParametersChanged()
                return
            }
            await self.rebuildRenderersAfterSystemWake(
                reason: reason, generation: generation, expectedFingerprints: expectedFingerprints
            )
            if self.wakeRecoveryGeneration == generation {
                self.wakeRecoveryRequests.removeAll()
                self.completedWakeRecoveryRequests.removeAll()
                self.sleepScreenFingerprints.removeAll()
                self.wakeRecoveryTask = nil
                // 恢复窗口结束后才允许普通断屏回收；唤醒过渡态不应拆掉暂时消失的屏。
                self.handleScreenParametersChanged()
            }
        }
    }

    private func rebuildRenderersAfterSystemWake(
        reason: String, generation: UInt64, expectedFingerprints: Set<String>
    ) async {
        let requests = wakeRecoveryRequests.values.sorted { $0.state.screenFingerprint < $1.state.screenFingerprint }
        for attempt in 1...WallpaperWakeTopologyPolicy.maximumRecoveryAttempts {
            guard !Task.isCancelled, !isTerminating, wakeRecoveryGeneration == generation else { return }
            let pending = requests.filter {
                wakeRecoveryRequests[$0.id] != nil && !completedWakeRecoveryRequests.contains($0.id)
            }
            guard !pending.isEmpty else { break }
            if attempt > 1 {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
            for request in pending {
                guard !Task.isCancelled, wakeRecoveryGeneration == generation else { return }
                guard wakeRecoveryRequests[request.id] != nil, !isSettingWallpaper else { continue }
                // 每个目标启动前重新等待稳定；前一屏交接耗时较长，不能复用它开始时的 NSScreen。
                guard await waitForStableWakeTopology(expected: expectedFingerprints, generation: generation)
                else { continue }
                guard wakeRecoveryRequests[request.id] != nil, !isSettingWallpaper else { continue }
                processPendingTermination()
                let state = request.state
                guard let screen = liveScreenForWakeRecovery(state),
                      FileManager.default.fileExists(atPath: state.path) else { continue }
                // 若别的入口更新了媒体/属性（而不只是重新枚举 screenID），旧恢复立即失效。
                if let current = renderState(for: screen),
                   current.path != state.path || current.renderKind != state.renderKind
                    || current.userProperties != state.userProperties {
                    wakeRecoveryRequests.removeValue(forKey: request.id)
                    continue
                }
                let userProperties = Self.mergeSceneConfigOverrides(
                    state.userProperties ?? SceneWallpaperPropertiesService.propertiesOverrideJSON(for: state.path),
                    wallpaperPath: state.path
                )
                do {
                    try await setWallpaper(
                        path: state.path,
                        targetScreens: [screen],
                        userProperties: userProperties,
                        forceRestart: true,
                        preserveAutoPauseState: true,
                        preserveExistingRendererUntilReady: state.renderKind == .scene,
                        requireAllTargetScreens: true,
                        wakeRecoveryRequestID: request.id
                    )
                } catch is CancellationError {
                    // 同屏新请求、再次睡眠或新 wake 代次都只取消旧意图，不记作 renderer 崩溃。
                } catch {
                    AppLogger.error(.wallpaper, "WallpaperEngineX wake recovery failed", metadata: [
                        "screen": screen.wallpaperScreenIdentifier,
                        "kind": state.renderKind.rawValue,
                        "attempt": attempt,
                        "error": error.localizedDescription
                    ])
                }
                let completed = completedWakeRecoveryRequests.contains(request.id)
                if completed {
                    wakeRecoveryRequests.removeValue(forKey: request.id)
                    AppLogger.info(.wallpaper, "WallpaperEngineX wake recovery completed", metadata: [
                        "reason": reason, "screen": screen.wallpaperScreenIdentifier, "attempt": attempt
                    ])
                } else if WallpaperWakeTopologyPolicy.shouldRetry(
                    attempt: attempt, requestIsCurrent: wakeRecoveryRequests[request.id] != nil, completed: completed
                ) {
                    AppLogger.info(.wallpaper, "WallpaperEngineX wake recovery queued bounded retry", metadata: [
                        "screen": screen.wallpaperScreenIdentifier, "attempt": attempt
                    ])
                }
            }
        }
        guard !Task.isCancelled, wakeRecoveryGeneration == generation else { return }
        if !wakeRecoveryRequests.isEmpty {
            AppLogger.error(.wallpaper, "WallpaperEngineX wake recovery exhausted bounded retries", metadata: [
                "screens": wakeRecoveryRequests.values.map { $0.state.screenFingerprint }.sorted().joined(separator: ",")
            ])
        }
        restoreDisplaySleepPausesAfterWake()
        DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()
    }

    private func relinkTargetScreens() {
        relinkRuntimeStateToCurrentScreens()
        for screen in NSScreen.screens where targetScreenFingerprints.contains(screen.wallpaperScreenFingerprint) {
            targetScreenIDs.insert(screen.wallpaperScreenIdentifier)
        }
    }

    /// NSScreenNumber 可能在显示器重连/重新枚举后变化。
    /// fingerprint 能找回同一块物理屏，但只补 targetScreenIDs 不够：
    /// 运行时字典仍以旧 ID 为 key 时，新的按屏 pause/resume 找不到旧 PID，
    /// 而旧 PID 还可能停留在 SIGSTOP 状态。
    private func relinkRuntimeStateToCurrentScreens() {
        var migrated: [(oldID: String, newID: String, pid: pid_t?)] = []

        for screen in NSScreen.screens {
            let newID = screen.wallpaperScreenIdentifier
            let fingerprint = screen.wallpaperScreenFingerprint

            let hasKnownFingerprint = targetScreenFingerprints.contains(fingerprint)
                || screenRenderStates.values.contains { $0.screenFingerprint == fingerprint }
            guard hasKnownFingerprint else { continue }

            let oldProcessEntry = screenProcesses.first(where: { entry in
                let key = entry.key
                let info = entry.value
                return key != newID
                    && info.screenID == key
                    && screenRenderStates[key]?.screenFingerprint == fingerprint
            })
            let oldStateEntry = screenRenderStates.first(where: { entry in
                entry.key != newID && entry.value.screenFingerprint == fingerprint
            })

            let oldID = oldProcessEntry?.key ?? oldStateEntry?.key
            guard let oldID, oldID != newID else { continue }

            // daemon 的窗口仍指向旧 NSScreenNumber，不能只迁移恢复记录就当作已绑定。
            if let old = webSlots.binding(for: oldID), old.fingerprint == fingerprint,
               !NSScreen.screens.contains(where: { $0.wallpaperScreenIdentifier == oldID }) {
                stopWebSlot(for: oldID)
            }

            if screenProcesses[newID] == nil,
               let oldProcess = screenProcesses.removeValue(forKey: oldID) {
                var updatedProcess = oldProcess
                updatedProcess.screenID = newID
                screenProcesses[newID] = updatedProcess
                migrated.append((oldID, newID, oldProcess.pid))
            }

            if let oldState = screenRenderStates.removeValue(forKey: oldID),
               screenRenderStates[newID] == nil {
                screenRenderStates[newID] = ScreenRenderState(
                    screenID: newID,
                    screenFingerprint: oldState.screenFingerprint,
                    path: oldState.path,
                    renderKind: oldState.renderKind,
                    userProperties: oldState.userProperties,
                    cliScreenIndex: oldState.cliScreenIndex
                )
            }

            if targetScreenIDs.remove(oldID) != nil {
                targetScreenIDs.insert(newID)
            }
            if perScreenPausedScreenIDs.remove(oldID) != nil {
                perScreenPausedScreenIDs.insert(newID)
            }
            if displaySleepPausedScreenIDs.remove(oldID) != nil {
                displaySleepPausedScreenIDs.insert(newID)
            }
            if let canvasSize = lastCanvasSizeByScreenID.removeValue(forKey: oldID) {
                lastCanvasSizeByScreenID[newID] = canvasSize
            }
        }

        guard !migrated.isEmpty else { return }

        for migration in migrated {
            guard let pid = migration.pid else { continue }
            let wasTrackedPaused = perScreenPausedScreenIDs.contains(migration.newID)
            if !wasTrackedPaused && !isExternalPaused {
                _ = kill(pid, SIGCONT)
            }
        }

        AppLogger.error(.wallpaper, "WallpaperEngineX relinked renderer screen identities", metadata: [
            "migrations": migrated.map {
                "\($0.oldID)->\($0.newID):pid=\($0.pid.map(String.init) ?? "none")"
            }.joined(separator: ","),
            "processScreens": screenProcesses.keys.sorted().joined(separator: ","),
            "stateScreens": screenRenderStates.keys.sorted().joined(separator: ","),
            "pausedScreens": perScreenPausedScreenIDs.sorted().joined(separator: ",")
        ])
    }

    /// 可视区域 crop 变更：scene 写入 `--crop-control` JSON，web 走 daemon IPC；
    /// 两者都支持拖拽期间实时热更新，无需重启渲染器。
    @MainActor
    private func handleCropDidChange(_ note: Notification) {
        guard !isSettingWallpaper else { return }
        guard let screenID = note.userInfo?["screenID"] as? String else { return }
        for screen in NSScreen.screens where screenID == "*" || screen.wallpaperScreenIdentifier == screenID {
            applyPersistedCrop(for: screen)
        }
    }

    /// 把当前屏已保存的可视区域写回正在跑的 Scene / Web 渲染器。
    /// 画布尺寸文件被热切换清掉时，用 `lastCanvasSizeByScreenID` 兜底，避免 crop 丢成全图 Cover。
    @MainActor
    private func applyPersistedCrop(for screen: NSScreen) {
        guard isManaging(screen: screen) else { return }
        if isWebWallpaperOn(screen: screen) {
            sendWebCropToWebDaemon(for: screen)
            return
        }
        guard isControllingExternalEngine else { return }
        let screenID = screen.wallpaperScreenIdentifier
        let info = screenProcesses[screenID]
            ?? screenProcesses.values.first(where: { $0.screenID == screenID })
        guard let cropControlURL = info?.cropControlURL else { return }

        let cropSettings = DisplayCropSettingsStore.shared.settings(for: screen)
        let f = screen.frame
        let screenW = Int((f.width * screen.backingScaleFactor).rounded())
        let screenH = Int((f.height * screen.backingScaleFactor).rounded())
        let freshSize = readCanvasSize(url: info?.canvasSizeURL)
        if let freshSize {
            lastCanvasSizeByScreenID[screenID] = freshSize
        }
        let knownSize = cropWallpaperSize(
            screen: screen,
            path: renderState(for: screen)?.path,
            canvasSizeURL: info?.canvasSizeURL,
            allowCachedCanvas: true
        )
        let nextCrop: UnitRect?
        let nextViewport: UnitRect?
        if cropSettings.shouldApplyCrop {
            let wallpaperSize = knownSize ?? CGSize(width: screenW, height: screenH)
            let isFillWithoutSize = knownSize == nil
                && cropSettings.displayMode == .fill && cropSettings.zoom >= 1
                && (cropSettings.aspectPreset == .autoFill
                    || (cropSettings.aspectPreset == .custom && cropSettings.customAspect == nil))
            if isFillWithoutSize {
                nextCrop = nil
                nextViewport = nil
            } else {
                let layout = CropLayoutEngine.compute(
                    wallpaperSize: wallpaperSize,
                    screenSize: CGSize(width: screenW, height: screenH),
                    settings: cropSettings)
                nextCrop = layout.wallpaperCropRect
                let vp = layout.viewportRect
                let isFullVp = abs(vp.x) < 1e-4 && abs(vp.y) < 1e-4
                    && abs(vp.w - 1) < 1e-4 && abs(vp.h - 1) < 1e-4
                nextViewport = isFullVp ? nil : vp
            }
        } else {
            nextCrop = nil
            nextViewport = nil
        }
        writeCropControl(url: cropControlURL, crop: nextCrop, viewport: nextViewport,
                         presentation: cropSettings.shouldApplyCrop && (cropSettings.displayMode != .fill || cropSettings.zoom < 1),
                         tiled: false,
                         colorHex: cropSettings.letterboxColorHex)
    }

    private func handleScreenParametersChanged() {
        guard !isTerminating else { return }
        screenChangeGeneration &+= 1
        let generation = screenChangeGeneration
        let screens = NSScreen.screens
        let onlineIDs = Set(screens.map(\.wallpaperScreenIdentifier))
        webSlots.trim(to: screens.count, onlineIDs: onlineIDs)
        // 自动暂停管理器会立即丢弃离线屏的追踪。快速拔插可能跳过延时清理，
        // 此处必须同步清掉过期的覆盖暂停，否则低覆盖时再也收不到相应的 resume。
        let disconnected = webCoveragePauses.subtracting(onlineIDs)
        if !disconnected.isEmpty { perScreenPausedScreenIDs.subtract(disconnected) }
        if isSettingWallpaper { pendingWebScreenChange = true }
        // 即使当前未接管，也可能只是静态/视频路径；这里仅处理外部引擎。
        // 但若仍有残留 render state / 进程，也要允许 orphan 清理。
        let hasManagedState = isControllingExternalEngine
            || !screenRenderStates.isEmpty
            || !screenProcesses.isEmpty
            || !wakeRecoveryRequests.isEmpty
        guard hasManagedState else { return }

        // wake 自己负责等待完整稳定拓扑和有限补恢复；普通 1.5s 通知任务不能抢先
        // 清 orphan / 重启，否则会把枚举过渡态当成真的断屏，并撤销原恢复令牌。
        // 恢复结束时会补调本函数。不以 isDisplayAsleep 拦截：漏掉唤醒通知会让
        // 该标志卡住，从而永久屏蔽热插拔处理。
        guard wakeRecoveryTask == nil else { return }

        // 系统通知风暴去抖：同签名（屏幕列表+设置态）15s 内只打一次 ERROR，
        // 其余降级 debug，避免唤醒期刷爆日志并加剧主线程压力。
        let logSignature = "\(isSettingWallpaper)|\(screenProcesses.keys.sorted().joined(separator: ","))|\(NSScreen.screens.map(\.wallpaperScreenIdentifier).joined(separator: ","))"
        if logSignature == lastScreenChangeLogSignature,
           Date().timeIntervalSince(lastScreenChangeLogSignatureAt) < 15 {
            AppLogger.debug(.wallpaper, "WallpaperEngineX screen parameters changed (重复通知已合并)", metadata: [
                "currentScreens": NSScreen.screens.map(\.wallpaperScreenIdentifier).joined(separator: ",")
            ])
        } else {
            lastScreenChangeLogSignature = logSignature
            lastScreenChangeLogSignatureAt = Date()
            AppLogger.error(.wallpaper, "WallpaperEngineX screen parameters changed", metadata: [
                "isSettingWallpaper": isSettingWallpaper,
                "processScreens": screenProcesses.keys.sorted().joined(separator: ","),
                "stateScreens": screenRenderStates.keys.sorted().joined(separator: ","),
                "targetIDs": targetScreenIDs.sorted().joined(separator: ","),
                "currentScreens": NSScreen.screens.map(\.wallpaperScreenIdentifier).joined(separator: ",")
            ])
        }
        guard !isSettingWallpaper else { return }

        // macOS 27：显示器参数变化（分辨率/缩放/Windo​​wManager 事件）会把
        // wallpaper-wgpu 的桌面窗口挤出当前 Space（渲染正常但桌面看不到），
        // 与 Space 切换同等处理，立即拉回。
        reassertRendererWindowsOnCurrentSpace()

        let previousConfigurations = lastAppliedScreenConfigurations
        relinkTargetScreens()

        screenChangeRestartWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                guard generation == self.screenChangeGeneration, !self.isTerminating,
                      self.wakeRecoveryTask == nil, !self.isDisplayAsleep else { return }
                if self.isSettingWallpaper {
                    self.pendingWebScreenChange = true
                    return
                }
                // 1) 先回收已断屏的 scene 进程 / web daemon（保留 restore 状态）
                let didCleanOrphans = await self.cleanupOrphanedScreenRuntimes()
                guard generation == self.screenChangeGeneration, !self.isTerminating,
                      self.wakeRecoveryTask == nil, !self.isDisplayAsleep else { return }
                if self.isSettingWallpaper {
                    self.pendingWebScreenChange = true
                    return
                }
                self.relinkTargetScreens()
                // 外接屏协调器在 1s 时可能已恢复新壁纸，不能重放通知到达时的旧记录。
                let statesBeforeRestart = self.screenRenderStates
                let currentConfigurations = self.currentTargetScreenConfigurations()
                let ordered = NSScreen.screensOrderedForDisplay
                let webPID = self.webRenderScreenIDs.isEmpty ? nil : Self.activeWebDaemonPID()
                let webWindows = webPID.flatMap { Self.desktopWindowSnapshot(ownedBy: $0) }

                // 2) 仅重启「仍在线且几何签名变了 / 应有运行时却缺失」的屏。
                //    拔掉副屏时主屏 scene 几何常不变 → 不 forceRestart。
                let previousByID = Dictionary(uniqueKeysWithValues: previousConfigurations.map { ($0.screenID, $0) })
                let screensNeedingRestart = self.activeTargetScreens().filter { screen in
                    let screenID = screen.wallpaperScreenIdentifier
                    let fingerprint = screen.wallpaperScreenFingerprint
                    let currentSig = ScreenConfigurationSignature(screen: screen)
                    // 与启动/热切换使用同一份 points + scale 几何身份。
                    let geometry = SceneRendererScreenGeometry(
                        windowFrame: screen.frame, backingScaleFactor: screen.backingScaleFactor)

                    let state = statesBeforeRestart[screenID]
                        ?? statesBeforeRestart.values.first { $0.screenFingerprint == fingerprint }

                    if let state, state.renderKind == .web {
                        guard WallpaperScreenIdentity.fingerprintsMatch(state.screenFingerprint, fingerprint),
                              let index = ordered.firstIndex(where: { $0.wallpaperScreenIdentifier == screenID })
                        else { return false }
                        if self.webSlots.needsRebind(screenID: screenID, index: index, fingerprint: fingerprint) {
                            return true
                        }
                        // 共享进程存在不代表本屏有窗口。其它 Space 或暂停的窗口仍计入；
                        // 列表读不到时不据此反复重建。
                        if let webWindows, let displayID = UInt32(screenID) {
                            let bounds = CGDisplayBounds(displayID)
                            if !bounds.isEmpty && !webWindows.contains(where: { DesktopWindowSnapshot.fits($0.bounds, display: bounds) }) {
                                return true
                            }
                        }
                        return webPID == nil && !Self.isLegacyDaemonRunning
                    }

                    if let state, state.renderKind == .scene {
                        let hasProcess = self.screenProcesses[screenID] != nil
                            || self.screenProcesses.values.contains { $0.screenID == screenID }
                        if !hasProcess {
                            return true
                        }
                        if let info = self.screenProcesses[screenID]
                            ?? self.screenProcesses.values.first(where: { $0.screenID == screenID }),
                           info.launchedScreenGeometry != geometry {
                            return true
                        }
                    }

                    if let previousSig = previousByID[screenID] {
                        return previousSig != currentSig
                    }

                    // screenID 变化（fingerprint relink）：进程在且尺寸一致则跳过
                    if let info = self.screenProcesses[screenID]
                        ?? self.screenProcesses.first(where: {
                            self.screenRenderStates[$0.key]?.screenFingerprint == fingerprint
                        })?.value,
                       info.launchedScreenGeometry == geometry {
                        return false
                    }

                    // 有 restore state 但无运行时 → 需要拉起（多为重插，正常由 ExternalDisplay 走 restore）
                    return state != nil && self.screenProcesses[screenID] == nil
                }

                if screensNeedingRestart.isEmpty {
                    self.lastAppliedScreenConfigurations = currentConfigurations
                    if didCleanOrphans {
                        print("[WallpaperEngineXBridge] 断屏 orphan 已清理，在线屏配置未变，跳过重启")
                    } else {
                        print("[WallpaperEngineXBridge] 忽略屏幕参数通知：目标显示器配置未变化")
                    }
                    return
                }

                guard self.isControllingExternalEngine || !self.screenRenderStates.isEmpty else { return }

                AppLogger.error(.wallpaper, "WallpaperEngineX restarting after screen change", metadata: [
                    "restartScreens": screensNeedingRestart.map(\.wallpaperScreenIdentifier).joined(separator: ","),
                    "statesBeforeRestart": statesBeforeRestart.keys.sorted().joined(separator: ","),
                    "didCleanOrphans": didCleanOrphans,
                    "hasLastPath": self.lastWallpaperPath != nil
                ])

                print("[WallpaperEngineXBridge] 屏幕参数已变更，重启受影响渲染进程")
                if !statesBeforeRestart.isEmpty {
                    for screen in screensNeedingRestart {
                        guard generation == self.screenChangeGeneration, !self.isSettingWallpaper,
                              !self.isTerminating, !self.isDisplayAsleep, self.wakeRecoveryTask == nil else { return }
                        let screenID = screen.wallpaperScreenIdentifier
                        let fingerprint = screen.wallpaperScreenFingerprint
                        guard let state = self.screenRenderStates[screenID]
                                ?? self.screenRenderStates.values.first(where: { $0.screenFingerprint == fingerprint })
                        else {
                            continue
                        }
                        if state.renderKind == .web {
                            guard WallpaperScreenIdentity.fingerprintsMatch(state.screenFingerprint, fingerprint),
                                  self.pendingCrossTypeTransition == nil,
                                  FileManager.default.fileExists(atPath: state.path) else { continue }
                            if let owner = self.webCrossTypeRequests[screenID],
                               !WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(owner, screenID: screenID) { continue }
                        }
                        let userProps = Self.mergeSceneConfigOverrides(
                            state.userProperties
                                ?? SceneWallpaperPropertiesService.propertiesOverrideJSON(for: state.path),
                            wallpaperPath: state.path
                        )
                        try? await self.setWallpaper(
                            path: state.path,
                            targetScreens: [screen],
                            userProperties: userProps,
                            forceRestart: true,
                            preserveAutoPauseState: state.renderKind == .web
                        )
                    }
                } else if let path = self.lastWallpaperPath {
                    let userProps = Self.mergeSceneConfigOverrides(
                        SceneWallpaperPropertiesService.propertiesOverrideJSON(for: path),
                        wallpaperPath: path
                    )
                    try? await self.setWallpaper(
                        path: path,
                        targetScreens: screensNeedingRestart,
                        userProperties: userProps,
                        forceRestart: true
                    )
                }

                self.lastAppliedScreenConfigurations = self.currentTargetScreenConfigurations()
            }
        }
        screenChangeRestartWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: workItem)
    }

    private func currentTargetScreenConfigurations() -> [ScreenConfigurationSignature] {
        activeTargetScreens()
            .map(ScreenConfigurationSignature.init(screen:))
            .sorted { lhs, rhs in
                lhs.screenID < rhs.screenID
            }
    }
}

// MARK: - Wallpaper Engine Project Type Detection

private func isWebWallpaper(path: String) -> Bool {
    detectWallpaperProjectType(path: path)?.lowercased() == "web"
}

private func detectWallpaperProjectType(path: String) -> String? {
    let fm = FileManager.default
    let url = URL(fileURLWithPath: path)
    let contentDir: URL

    if url.pathExtension.lowercased() == "pkg" {
        guard let extracted = extractPKG(at: url) else { return nil }
        contentDir = extracted
    } else {
        contentDir = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: url)
    }

    let projectJSON = contentDir.appendingPathComponent("project.json")
    if fm.fileExists(atPath: projectJSON.path),
       let data = try? Data(contentsOf: projectJSON),
       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        if let type = json["type"] as? String, !type.isEmpty {
            return type
        }
        if json["preset"] != nil {
            return "web"
        }
        if let file = json["file"] as? String {
            let ext = (file as NSString).pathExtension.lowercased()
            if ext == "html" || ext == "htm" { return "web" }
            if ext == "json", file.lowercased().contains("scene") { return "scene" }
            if ["mp4", "mov", "webm", "avi"].contains(ext) { return "video" }
        }
    }

    guard let entries = try? fm.contentsOfDirectory(at: contentDir, includingPropertiesForKeys: nil) else {
        return nil
    }
    let names = entries.map { $0.lastPathComponent.lowercased() }
    let exts = entries.map { $0.pathExtension.lowercased() }
    if exts.contains("html") || exts.contains("htm") { return "web" }
    if names.contains(where: { $0.hasSuffix(".scene.pkg") || $0 == "scene.pkg" }) { return "scene" }
    if exts.contains("mp4") || exts.contains("mov") || exts.contains("webm") { return "video" }
    if exts.contains("pkg") { return "scene" }
    return nil
}

private func extractPKG(at url: URL) -> URL? {
    let fm = FileManager.default
    let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("wallpaperengine_pkg_\(url.deletingPathExtension().lastPathComponent)_\(UUID().uuidString.prefix(8))")
    try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    process.arguments = ["-o", "-q", url.path, "-d", tempDir.path]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice

    do {
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? tempDir : nil
    } catch {
        print("[WallpaperEngineXBridge] extractPKG failed: \(error.localizedDescription)")
        return nil
    }
}

// MARK: - 错误类型

enum WallpaperEngineError: LocalizedError {
    case notInstalled
    case cliNotFound
    case legacyCliNotFound
    case screenCaptureDenied
    case executionFailed(String)
    /// 安装包缺少 scene 渲染器组件（异常安装或架构装错），入口占位短路。
    case sceneRendererUnavailable

    /// CPU 架构不匹配时的用户可见文案。两个架构包各自携带匹配的 wallpaper-wgpu，
    /// 只有装错架构包时才会撞上，而系统原文案是「未能完成该操作。可执行文件中CPU类型不正确」，
    /// 用户看到后只能来问「CPU类型不正确是什么意思」，所以换成能自解释的说法。
    static var unsupportedIntelCPUDescription: String { LocalizationService.shared.t("场景渲染器与当前处理器架构不匹配：请确认安装包架构（arm64 / x86_64）与本机一致") }

    /// `posix_spawn` 在 CPU 架构不匹配时返回 EBADARCH；LaunchServices 路径则给出
    /// 本地化文案，所以 errno 与文案双保险。
    static func isCPUTypeMismatch(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(EBADARCH) { return true }
        let text = nsError.localizedDescription
        return text.contains("Bad CPU type")
            || text.contains("CPU类型")
            || text.contains("not supported on this type of Mac")
    }

    /// 渲染器启动失败给用户看的说明：架构不匹配换成可读文案，其它错误保持系统原文。
    static func userFacingLaunchFailure(_ error: Error) -> String {
        isCPUTypeMismatch(error) ? unsupportedIntelCPUDescription : (error as NSError).localizedDescription
    }

    var errorDescription: String? {
        switch self {
        case .notInstalled: return t("Wallpaper Engine 未安装")
        case .cliNotFound: return t("未找到 wallpaper-wgpu 二进制文件")
        case .legacyCliNotFound: return t("未找到 wallpaperengine-cli 二进制文件")
        case .screenCaptureDenied: return t("屏幕录制权限被拒绝，请在「系统设置 → 隐私与安全性 → 屏幕录制」中允许本应用后重试")
        case .executionFailed(let msg): return msg
        case .sceneRendererUnavailable: return WallpaperEngineAvailability.sceneUnsupportedReason
        }
    }
}

// MARK: - Scene 安全交接：静态图先行 → 真实首帧 → 淡出

/// 一次 Scene 设置请求的事务上下文（入口即建立）。
@MainActor
struct SceneHandoffTransaction {
    let requestID: String
    let contentRoot: String
    let contentIdentity: String
    /// 一次性解析出的有效属性快照：过渡图生成与运行时共用，禁止两边各自重新合并。
    let effectiveProperties: String?
    let tokens: [String: SceneScreenOwnershipTable.Token]
    let crossTypeRequest: WallpaperCrossTypeTransitionCoordinator.RequestToken
    /// 过渡图以临时覆盖窗展示成功的屏（系统壁纸同步关闭 / 写桌面失败时的回退）。
    var posterScreenIDs: Set<String>
    /// 系统桌面或扩展底图已确认的屏：这些屏要拆掉旧动态窗口露出新底图，
    /// 让菜单栏 backdrop 在渲染器出现前采样；渲染器一律冷启动（不热重载旧窗口）。
    var desktopScreenIDs: Set<String> = []
    /// Durable publication only; pending sources are not desktop/frame-ready evidence.
    var publishedSourceScreenIDs: Set<String> = []
    var samplingScreenIDs: Set<String> { desktopScreenIDs }
    var desktopConfirmedAt: Date?
    var initialVariant: TimeBakeVariant?
    let startedAt: Date

    func owner(for screenID: String) -> SceneTransitionPosterPresenter.Owner? {
        guard let token = tokens[screenID] else { return nil }
        return .init(requestID: token.requestID, screenID: screenID, generation: token.generation)
    }
}

enum SceneHandoffScreenResult: Equatable {
    case ready
    case failed(String)
}

extension WallpaperEngineXBridge {
    /// Read-only ownership check: a time change must never claim a new
    /// cross-type request, supersede a manual switch or restart a renderer.
    func variantOwner(on screen: NSScreen) -> String? {
        let id = screen.wallpaperScreenIdentifier
        guard !sceneHandoffInFlightScreenIDs.contains(id), let state = screenRenderStates[id] else { return nil }
        switch state.renderKind {
        case .web:
            guard let owner = webCrossTypeRequests[id],
                  WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(owner, screenID: id) else { return nil }
            return "web:\(owner.generationsByScreen[id] ?? 0)"
        case .scene:
            guard let owner = presentedSceneOwners[id],
                  WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(owner, screenID: id),
                  let session = sceneHandoffSessions[id], let request = sceneOwnership.owners[id],
                  let process = screenProcesses[id], process.pid == session.pid, process.process.isRunning else { return nil }
            return "scene:\(session.sessionID):\(request)"
        }
    }

    func adaptedTimePoster(_ poster: URL, on screen: NSScreen, itemID: String, variant: TimeBakeVariant) -> URL? {
        guard let state = renderState(for: screen) else { return nil }
        guard state.renderKind == .scene else { return poster }
        let crop = Self.cropArguments(sceneInitialCropLayout(screen: screen, path: state.path),
                                      colorHex: DisplayCropSettingsStore.shared.settings(for: screen).letterboxColorHex)
        let size = WallpaperPosterGeometry.evenPixelSize(widthPoints: screen.frame.width,
            heightPoints: screen.frame.height, scale: screen.backingScaleFactor)
        let spec = SceneTransitionPosterSpec(itemID: itemID, pixelWidth: size.width, pixelHeight: size.height,
            backingScale: Double(screen.backingScaleFactor), cropSignature: crop.signature,
            timeVariantID: variant.id, timeVariantSourceVersion: variant.transitionSourceVersion)
        return VideoThumbnailCache.shared.adoptSceneTransitionPoster(fromExistingPoster: poster, spec: spec)
    }

    enum SampleResult { case restored, deferred, unsupported, failed }

    func sampleTimeVariant(on screen: NSScreen, isCurrent: @escaping @MainActor () -> Bool) async -> SampleResult {
        let id = screen.wallpaperScreenIdentifier
        guard isCurrent(), let session = sceneHandoffSessions[id], let request = sceneOwnership.owners[id],
              let generation = sceneOwnership.generations[id], screenProcesses[id]?.pid == session.pid,
              activeDesktopSamples[id] == nil else { return .failed }
        guard !isDisplayAsleep, !isImmersionModeActive, !isPaused(screenID: id),
              !VideoWallpaperManager.shared.isScreenLocked, !Self.isProcessStopped(pid: session.pid) else { return .deferred }
        guard let status = SceneHandoffStatus.read(from: session.statusURL) else { return .failed }
        guard status.capabilities.contains("desktop-sample-v1") else { return .unsupported }
        nextDesktopSample &+= 1
        guard let sample = SceneDesktopSample(status: status, session: session.sessionID, pid: session.pid,
            owner: .init(requestID: request, screenID: id, generation: generation),
            accepted: session.nextSeq - 1, sequence: nextDesktopSample, now: Date()) else { return .failed }
        let url = session.statusURL.appendingPathExtension("sample")
        do { try JSONEncoder().encode(sample).write(to: url, options: .atomic) }
        catch { return .failed }
        activeDesktopSamples[id] = session.pid
        defer {
            try? FileManager.default.removeItem(at: url)
            activeDesktopSamples[id] = nil
            if screenProcesses[id]?.pid == session.pid, sceneHandoffSessions[id]?.sessionID == session.sessionID,
               perScreenPausedScreenIDs.contains(id), !isSettingWallpaper, !isTerminating {
                pauseWallpaper(for: id, reason: "deferredUntilDesktopRestore")
            }
        }
        // Keep the pause barrier even when a newer request cancels the caller.
        // Sidecar validity is 1.6s; the renderer restores itself after 400ms.
        let deadline = ContinuousClock.now + .milliseconds(2400)
        var revoked = false
        while ContinuousClock.now < deadline {
            if !revoked && (!isCurrent() || isDisplayAsleep || isImmersionModeActive || VideoWallpaperManager.shared.isScreenLocked) {
                revoked = true
                try? FileManager.default.removeItem(at: url)
            }
            if let reply = SceneHandoffStatus.read(from: session.statusURL), sample.restored(by: reply) {
                return revoked ? .deferred : .restored
            }
            if screenProcesses[id]?.pid != session.pid { return .failed }
            await withCheckedContinuation { continuation in
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60)) { continuation.resume() }
            }
        }
        return revoked || isPaused(screenID: id) ? .deferred : .failed
    }

    /// 初始裁剪：与实时启动传给渲染器的 `--crop` / `--crop-viewport` 完全一致。
    fileprivate func sceneInitialCropLayout(screen: NSScreen, path: String) -> (crop: UnitRect, viewport: UnitRect, presentation: Bool, tiled: Bool)? {
        let cropSettings = DisplayCropSettingsStore.shared.settings(for: screen)
        guard cropSettings.shouldApplyCrop else { return nil }
        let w = Int((screen.frame.width * screen.backingScaleFactor).rounded())
        let h = Int((screen.frame.height * screen.backingScaleFactor).rounded())
        let wallpaperSize = cropWallpaperSize(screen: screen, path: path, canvasSizeURL: nil, allowCachedCanvas: false)
        let missingCanvasForLegacyFill = wallpaperSize == nil
            && cropSettings.displayMode == .fill
            && cropSettings.zoom >= 1
            && (cropSettings.aspectPreset == .autoFill
                || (cropSettings.aspectPreset == .custom && cropSettings.customAspect == nil))
        if missingCanvasForLegacyFill {
            return nil
        }
        let layout = CropLayoutEngine.compute(
            wallpaperSize: wallpaperSize ?? CGSize(width: w, height: h),
            screenSize: CGSize(width: w, height: h),
            settings: cropSettings
        )
        return (layout.wallpaperCropRect, layout.viewportRect,
                cropSettings.displayMode != .fill || cropSettings.zoom < 1, layout.isTiled)
    }

    private static func cropBackgroundArgument(_ colorHex: String) -> String {
        let components = CropLayoutEngine.parseColorHex(colorHex).components ?? [0, 0, 0, 1]
        let rgba: [CGFloat]
        if components.count >= 4 {
            rgba = Array(components.prefix(4))
        } else if components.count == 2 {
            rgba = [components[0], components[0], components[0], components[1]]
        } else if components.count == 1 {
            rgba = [components[0], components[0], components[0], 1]
        } else {
            rgba = [0, 0, 0, 1]
        }
        return rgba.map { String(format: "%.6f", Double($0)) }.joined(separator: ",")
    }

    fileprivate static func cropArguments(_ layout: (crop: UnitRect, viewport: UnitRect, presentation: Bool, tiled: Bool)?, colorHex: String = "000000") -> (args: [String], signature: String) {
        guard let layout else { return ([], "none") }
        let c = layout.crop, v = layout.viewport
        var args = ["--crop", "\(c.x),\(c.y),\(c.w),\(c.h)"]
        let fullVP = abs(v.x) < 1e-4 && abs(v.y) < 1e-4 && abs(v.w - 1) < 1e-4 && abs(v.h - 1) < 1e-4
        if !fullVP { args += ["--crop-viewport", "\(v.x),\(v.y),\(v.w),\(v.h)"] }
        if layout.presentation { args += ["--crop-presentation", "--crop-background", cropBackgroundArgument(colorHex)] }
        if layout.tiled { args += ["--crop-tiled"] }
        return (args, args.joined(separator: " "))
    }

    /// 该屏当前是否有需要保护的旧动态内容（视频 / Scene / Web / 持久静态层 / 上一次过渡图）。
    fileprivate func screenHasOldContentToProtect(_ screen: NSScreen) -> Bool {
        let id = screen.wallpaperScreenIdentifier
        return VideoWallpaperManager.shared.hasNativeVideoWallpaper(on: [screen])
            || screenProcesses[id] != nil
            || screenRenderStates[id] != nil
            || StaticImageWallpaperOverlayManager.shared.hasActiveWallpaper(on: [screen])
            || SceneTransitionPosterPresenter.shared.hasPoster(on: id)
    }

    fileprivate func isSceneHandoffCurrent(_ tx: SceneHandoffTransaction, generation: UInt64) -> Bool {
        wallpaperSwitchGeneration == generation
            && !Task.isCancelled
            && tx.tokens.values.allSatisfy { sceneOwnership.isCurrent($0) }
            && WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(tx.crossTypeRequest)
    }

    fileprivate func endSceneHandoff(_ tx: SceneHandoffTransaction) {
        sceneHandoffInFlightScreenIDs.subtract(tx.tokens.keys)
    }

    /// 视频 / 静态图 / Web 接管或停止某屏时：该屏 Scene 请求作废，过渡图收掉。
    func releaseSceneHandoff(screenIDs: [String], reason: String) {
        for id in screenIDs {
            sceneOwnership.invalidate(screenID: id)
            presentedSceneOwners[id] = nil
        }
        SceneTransitionPosterPresenter.shared.releaseScreens(screenIDs, reason: reason)
    }

    /// 阶段一+二：固定身份 → 准备逐屏精确过渡图 → 展示并通过屏障。
    /// 返回 nil = 被更新请求取代（调用方静默退出）；抛错 = 失败且旧壁纸保持原样。
    fileprivate func beginSceneHandoff(
        resolvedPath: String,
        screens: [NSScreen],
        userProperties: String?,
        generation: UInt64,
        crossTypeRequest: WallpaperCrossTypeTransitionCoordinator.RequestToken
    ) async throws -> SceneHandoffTransaction? {
        guard let cliURL = Self.resolvedCLIExecutableURL() else { throw WallpaperEngineError.cliNotFound }
        guard SceneHandoffProtocol.binarySupportsHandoff(at: cliURL) else {
            throw WallpaperEngineError.executionFailed(
                String(format: LocalizationService.shared.t("当前 wallpaper-wgpu 不支持安全交接协议（缺少 %@），已保留原壁纸"), String(describing: SceneHandoffProtocol.capabilityMarker))
            )
        }
        let effective = Self.mergeSceneConfigOverrides(userProperties, wallpaperPath: resolvedPath)
        let contentDigest = SceneHandoffIdentity.contentDigest(projectRoot: resolvedPath)
        let propertiesDigest = SceneHandoffIdentity.propertiesDigest(effective)
        let requestID = UUID().uuidString
        let screenIDs = screens.map(\.wallpaperScreenIdentifier)
        let tokens = sceneOwnership.claim(requestID: requestID, screenIDs: screenIDs)
        sceneHandoffInFlightScreenIDs.formUnion(screenIDs)
        var tx = SceneHandoffTransaction(
            requestID: requestID,
            contentRoot: resolvedPath,
            contentIdentity: SceneHandoffIdentity.contentIdentity(contentDigest: contentDigest, propertiesDigest: propertiesDigest),
            effectiveProperties: effective,
            tokens: tokens,
            crossTypeRequest: crossTypeRequest,
            posterScreenIDs: [],
            startedAt: Date()
        )
        let snapshot = tx
        let isCurrent: @MainActor () -> Bool = { [weak self] in
            self?.isSceneHandoffCurrent(snapshot, generation: generation) ?? false
        }

        var targets: [SceneOfflineBakeService.TransitionPosterTarget] = []
        for screen in screens {
            let crop = Self.cropArguments(sceneInitialCropLayout(screen: screen, path: resolvedPath),
                                          colorHex: DisplayCropSettingsStore.shared.settings(for: screen).letterboxColorHex)
            targets.append(.init(
                screenID: screen.wallpaperScreenIdentifier,
                pixelSize: WallpaperPosterGeometry.evenPixelSize(
                    widthPoints: screen.frame.width,
                    heightPoints: screen.frame.height,
                    scale: screen.backingScaleFactor
                ),
                backingScale: Double(screen.backingScaleFactor),
                cropSignature: crop.signature,
                cropArguments: crop.args
            ))
        }

        let prepareStarted = Date()
        if let bundle = SceneOfflineBakeService.downloadedRecord(forResolvedContentRoot: URL(fileURLWithPath: resolvedPath))?.timeBakeBundle,
           bundle.isEnabledAndActive { tx.initialVariant = bundle.targetVariant(at: .now) }
        let outcomes = await SceneOfflineBakeService.prepareTransitionPosters(
            contentRoot: URL(fileURLWithPath: resolvedPath),
            effectiveProperties: effective,
            targets: targets,
            reason: "setWallpaper",
            isCurrent: isCurrent
        )
        let prepareMS = Int(Date().timeIntervalSince(prepareStarted) * 1000)
        guard isCurrent() else { endSceneHandoff(tx); return nil }

        // 先判定全部屏能否继续，再展示：避免一半屏已盖图、一半屏因失败中止。
        var plan: [(NSScreen, URL)] = []
        for screen in screens {
            let id = screen.wallpaperScreenIdentifier
            if let url = outcomes[id]?.imageURL {
                plan.append((screen, url))
                continue
            }
            let why = outcomes[id].map { "\($0)" } ?? "missing"
            if screenHasOldContentToProtect(screen) {
                endSceneHandoff(tx)
                throw WallpaperEngineError.executionFailed(String(format: LocalizationService.shared.t("Scene 过渡静态图准备失败（%@: %@），已保留原壁纸"), String(describing: id), String(describing: why)))
            }
            AppLogger.error(.wallpaper, "[SceneHandoff] 过渡图准备失败但无旧内容需保护，直接加载", metadata: [
                "screenID": id, "outcome": why
            ])
        }

        let presentStarted = Date()
        // 首选：过渡图直接写成系统桌面（读回确认），随后旧动态窗被拆掉、真实桌面露出，
        // 菜单栏 backdrop 在渲染器出现前就能采样到新图；渲染器保持不透明，不靠半透明持续合成。
        let useSystemDesktop = SceneOfflineBakeService.canUseSystemDesktopForSceneTransition
        var useExtensionSource = false
        if #available(macOS 26.0, *) {
            useExtensionSource = VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection
        }
        let existingSource = useExtensionSource
            ? SceneOfflineBakeService.existingBakedSource(for: URL(fileURLWithPath: resolvedPath)) : nil
        var sourceResults: [UInt32: WallpaperSourceReadiness] = [:]
        if #available(macOS 26.0, *), let source = existingSource, !plan.isEmpty {
            let displayIDs = plan.compactMap {
                ($0.0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            }
            if !displayIDs.isEmpty {
                let anyExtensionActive = VideoWallpaperManager.shared.isLockScreenExtensionActive
                    || displayIDs.contains { WallpaperExtensionSocketServer.shared.hasActivePipeline(for: $0) }
                let readyTimeout: TimeInterval = anyExtensionActive ? 12 : 1.0
                let results = await LockScreenWallpaperService.shared.publishLocalDecodeSource(
                    videoURL: source.videoURL, videoID: source.videoID, displayIDs: displayIDs,
                    waitForReady: true, readyTimeout: readyTimeout, isCurrent: isCurrent
                )
                guard isCurrent() else { endSceneHandoff(tx); return nil }
                guard let results, !results.values.contains(.failed) else {
                    endSceneHandoff(tx)
                    throw WallpaperEngineError.executionFailed(LocalizationService.shared.t("Scene 锁屏视频源发布或应用失败"))
                }
                sourceResults = results
            }
        }
        for (screen, url) in plan {
                let id = screen.wallpaperScreenIdentifier
                guard let owner = tx.owner(for: id) else { continue }
                if #available(macOS 26.0, *), useExtensionSource,
                   let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    let displayID = number.uint32Value
                    if existingSource == nil {
                        do {
                            let extensionActive = VideoWallpaperManager.shared.isLockScreenExtensionActive
                                || WallpaperExtensionSocketServer.shared.hasActivePipeline(for: displayID)
                            let readyTimeout: TimeInterval = extensionActive ? 12 : 1.0
                            let results = try await LockScreenWallpaperService.shared.publishStaticImageSource(
                                imageURL: url, displayIDs: [displayID],
                                alreadyCropped: true, waitForReady: true, readyTimeout: readyTimeout,
                                isCurrent: isCurrent
                            )
                            sourceResults[displayID] = results[displayID]
                        } catch {
                            endSceneHandoff(tx)
                            throw error
                        }
                        guard isCurrent() else { endSceneHandoff(tx); return nil }
                    }
                    guard let result = sourceResults[displayID], result != .failed else {
                        endSceneHandoff(tx)
                        throw WallpaperEngineError.executionFailed(LocalizationService.shared.t("Scene 锁屏静态源发布或应用失败"))
                    }
                    tx.publishedSourceScreenIDs.insert(id)
                    if result == .ready {
                        tx.desktopScreenIDs.insert(id)
                        tx.desktopConfirmedAt = tx.desktopConfirmedAt ?? Date()
                        if SceneTransitionPosterPresenter.shared.hasPoster(on: id) {
                            SceneTransitionPosterPresenter.shared.releaseScreens([id], reason: "desktopExposed")
                        }
                        continue
                    }
                    AppLogger.info(.wallpaper, "[SceneHandoff] 锁屏源已发布，等待系统加载；桌面沿用过渡图", metadata: ["screenID": id])
                }
                if useSystemDesktop && !useExtensionSource {
                    let desktopStarted = Date()
                    let ok = await SceneOfflineBakeService.applyTransitionPosterAsSystemDesktop(
                        url, screens: [screen], reason: "sceneHandoff", isCurrent: isCurrent
                    )
                    guard isCurrent() else { endSceneHandoff(tx); return nil }
                    AppLogger.error(.wallpaper, "[SceneHandoff] 过渡图写系统桌面", metadata: [
                        "screenID": id,
                        "ok": ok ? "1" : "0",
                        "desktopWriteMS": String(Int(Date().timeIntervalSince(desktopStarted) * 1000))
                    ])
                    if ok {
                        tx.desktopScreenIDs.insert(id)
                        tx.desktopConfirmedAt = tx.desktopConfirmedAt ?? Date()
                        // 上一个请求遗留的覆盖层会挡住真实桌面，必须撤掉。
                        if SceneTransitionPosterPresenter.shared.hasPoster(on: id) {
                            SceneTransitionPosterPresenter.shared.releaseScreens([id], reason: "desktopExposed")
                        }
                        continue
                    }
                }
                do {
                    try await SceneTransitionPosterPresenter.shared.present(
                        imageURL: url, on: screen, owner: owner, isCurrent: isCurrent
                    )
                    tx.posterScreenIDs.insert(id)
                } catch {
                    guard isCurrent() else { endSceneHandoff(tx); return nil }
                    if screenHasOldContentToProtect(screen) {
                        // 撤掉本请求已盖上的过渡图，旧动态内容仍在后面原样露出。
                        for shown in tx.posterScreenIDs.union([id]) {
                            if let o = tx.owner(for: shown) { SceneTransitionPosterPresenter.shared.remove(owner: o) }
                        }
                        endSceneHandoff(tx)
                        throw WallpaperEngineError.executionFailed(
                            String(format: LocalizationService.shared.t("Scene 过渡静态图展示屏障未通过（%@），已保留原壁纸"), String(describing: error.localizedDescription))
                        )
                    }
                    AppLogger.error(.wallpaper, "[SceneHandoff] 展示屏障未通过但无旧内容需保护，继续", metadata: [
                        "screenID": id, "error": error.localizedDescription
                    ])
                }
        }
        AppLogger.error(.wallpaper, "[SceneHandoff] 静态图已接管画面", metadata: [
            "requestID": requestID,
            "screens": screenIDs.sorted().joined(separator: ","),
            "posterScreens": tx.posterScreenIDs.sorted().joined(separator: ","),
            "desktopScreens": tx.desktopScreenIDs.sorted().joined(separator: ","),
            "prepareMS": String(prepareMS),
            "presentMS": String(Int(Date().timeIntervalSince(presentStarted) * 1000)),
            "clickToPosterMS": String(Int(Date().timeIntervalSince(tx.startedAt) * 1000))
        ])
        return tx
    }

    /// 阶段四：等每屏「本请求」的真实窗口首帧 + GPU 完成。
    /// 预算按每屏实际启动 / 接受加载命令的时刻起算；控制确认与加载超时分开报错。
    /// 返回 nil = 被更新请求取代。
    fileprivate func waitForSceneHandoffReady(
        _ tx: SceneHandoffTransaction,
        commands: [String: SceneHandoffCommand],
        budgetStarts: [String: Date],
        generation: UInt64
    ) async -> [String: SceneHandoffScreenResult]? {
        let loadBudget = sceneHandoffContentLoadBudget
        let ackBudget: TimeInterval = 4
        let startupBudget = sceneHandoffStartupBudget
        var results: [String: SceneHandoffScreenResult] = [:]
        var acknowledgedScreenIDs: Set<String> = []
        while results.count < commands.count {
            guard isSceneHandoffCurrent(tx, generation: generation) else { return nil }
            for (screenID, command) in commands where results[screenID] == nil {
                // 先消费终止事件：启动即崩溃时，所有权和真实退出原因优先于超时判断。
                processPendingTermination()
                guard let session = sceneHandoffSessions[screenID],
                      let info = screenProcesses[screenID], info.pid == session.pid else {
                    results[screenID] = .failed(LocalizationService.shared.t("渲染进程所有权已变化")); continue
                }
                if let termination = info.handoffTermination {
                    results[screenID] = .failed(String(format: LocalizationService.shared.t("渲染进程在场景加载前退出：%@"), String(describing: termination.reason))); continue
                }
                guard info.process.isRunning, kill(info.pid, 0) == 0 else {
                    results[screenID] = .failed(LocalizationService.shared.t("渲染进程已退出，但未收到退出状态")); continue
                }
                guard let screen = SceneTransitionPosterPresenter.liveScreen(id: screenID),
                      SceneRendererScreenGeometry(windowFrame: screen.frame,
                                                  backingScaleFactor: screen.backingScaleFactor) == info.launchedScreenGeometry else {
                    results[screenID] = .failed(LocalizationService.shared.t("目标显示器已失效或几何已变化")); continue
                }
                let elapsed = Date().timeIntervalSince(budgetStarts[screenID] ?? tx.startedAt)
                let status = SceneHandoffStatus.read(from: session.statusURL)
                let readiness = SceneHandoffProtocol.evaluate(status, expected: command.expectation)
                let awaitingAcceptance: Bool
                switch readiness {
                case .pending("missing"), .pending("awaitingAccept"), .stale, .unsupported:
                    awaitingAcceptance = true
                default:
                    awaitingAcceptance = false
                }
                if !awaitingAcceptance, acknowledgedScreenIDs.insert(screenID).inserted {
                    AppLogger.error(.wallpaper, "[SceneHandoff] 渲染器已确认控制命令", metadata: [
                        "screenID": screenID, "requestID": tx.requestID,
                        "pid": session.pid, "acceptedSeq": status?.acceptedSeq ?? 0,
                        "ackMS": String(Int(elapsed * 1000)), "phase": status?.phase ?? "missing"
                    ])
                }
                switch readiness {
                case .ready:
                    results[screenID] = .ready
                    // desktopExposedMS = 过渡图读回确认 → 渲染器窗口出现，即菜单栏可采样新桌面的窗口期上界
                    // （旧窗在启动循环里才被拆，实际露出时长略短）。
                    let exposedMS: String = {
                        guard tx.samplingScreenIDs.contains(screenID), let at = tx.desktopConfirmedAt else { return "-" }
                        return String(Int(Date().timeIntervalSince(at) * 1000))
                    }()
                    AppLogger.error(.wallpaper, "[SceneHandoff] 真实首帧已就绪", metadata: [
                        "screenID": screenID, "requestID": tx.requestID,
                        "loadMS": String(Int(elapsed * 1000)),
                        "desktopExposedMS": exposedMS
                    ])
                case .failed(let code, let message):
                    results[screenID] = .failed(String(format: LocalizationService.shared.t("渲染器报告失败 %@: %@"), String(describing: code), String(describing: message)))
                case .unsupported(let why):
                    results[screenID] = .failed(String(format: LocalizationService.shared.t("渲染器不支持安全交接协议：%@"), String(describing: why)))
                case .pending(let phase):
                    if phase == "missing", elapsed > startupBudget {
                        results[screenID] = .failed(String(format: LocalizationService.shared.t("渲染器入口未产生状态（%@s），请查看渲染器日志"), String(describing: Int(startupBudget))))
                    } else if phase == "awaitingAccept", elapsed > ackBudget {
                        results[screenID] = .failed(String(format: LocalizationService.shared.t("控制命令未被渲染器确认（%@s）"), String(describing: Int(ackBudget))))
                    } else if elapsed > loadBudget {
                        results[screenID] = .failed(String(format: LocalizationService.shared.t("场景加载超时（%@s，阶段 %@）"), String(describing: Int(loadBudget)), String(describing: phase)))
                    }
                case .stale:
                    if elapsed > ackBudget {
                        results[screenID] = .failed(String(format: LocalizationService.shared.t("渲染器状态仍属于旧请求（%@s）"), String(describing: Int(ackBudget))))
                    }
                }
            }
            if results.count < commands.count {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        guard isSceneHandoffCurrent(tx, generation: generation) else { return nil }
        return results
    }

    /// 阶段五：在同一次主线程提交里淡出就绪屏的过渡图。
    fileprivate func revealSceneHandoff(_ tx: SceneHandoffTransaction, screenIDs: [String], generation: UInt64) async -> Bool {
        let owners = screenIDs.filter { tx.posterScreenIDs.contains($0) }.compactMap { tx.owner(for: $0) }
        guard !owners.isEmpty else { return isSceneHandoffCurrent(tx, generation: generation) }
        let started = Date()
        let ok = await SceneTransitionPosterPresenter.shared.fadeOut(owners: owners) { [weak self] in
            self?.isSceneHandoffCurrent(tx, generation: generation) ?? false
        }
        AppLogger.error(.wallpaper, "[SceneHandoff] 过渡图淡出", metadata: [
            "requestID": tx.requestID,
            "screens": screenIDs.sorted().joined(separator: ","),
            "completed": ok,
            "fadeMS": String(Int(Date().timeIntervalSince(started) * 1000)),
            "totalMS": String(Int(Date().timeIntervalSince(tx.startedAt) * 1000))
        ])
        return ok
    }

    /// 停进程会清掉 status，下一次启动会截断 screen 日志：先留一份有界诊断（每屏只保留最近一次）。
    private func preserveSceneHandoffFailure(_ tx: SceneHandoffTransaction, screenID: String, reason: String) {
        guard reason != "superseded",
              let session = sceneHandoffSessions[screenID],
              let info = screenProcesses[screenID], info.pid == session.pid else { return }
        let status = SceneHandoffStatus.read(from: session.statusURL)
        var diagnostic: [String: Any] = [
            "screenID": screenID, "requestID": tx.requestID, "sessionID": session.sessionID,
            "pid": session.pid, "reason": reason, "capturedAt": Date().timeIntervalSince1970,
            "phase": status?.phase ?? "missingOrUnreadable", "acceptedSeq": status?.acceptedSeq ?? 0,
            "contentPrepared": status?.contentPrepared ?? false, "windowOrdered": status?.windowOrdered ?? false
        ]
        if let data = try? Data(contentsOf: session.statusURL), data.count <= 16_384,
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            diagnostic["rendererStatus"] = object
        }
        let logURL = Self.rendererLogURL(screenID: screenID)
        if let logURL, let handle = try? FileHandle(forReadingFrom: logURL) {
            defer { try? handle.close() }
            if let end = try? handle.seekToEnd() {
                try? handle.seek(toOffset: end > 12_288 ? end - 12_288 : 0)
                if let tail = try? handle.read(upToCount: 12_288) {
                    diagnostic["rendererLogTail"] = String(decoding: tail, as: UTF8.self)
                }
            }
        }
        let snapshotURL = logURL?.deletingPathExtension().appendingPathExtension("handoff-failure.json")
        if let snapshotURL, let data = try? JSONSerialization.data(withJSONObject: diagnostic, options: [.sortedKeys]) {
            try? data.write(to: snapshotURL, options: .atomic)
        }
        AppLogger.error(.wallpaper, "[SceneHandoff] 失败前状态快照", metadata: [
            "screenID": screenID, "requestID": tx.requestID, "pid": session.pid,
            "phase": status?.phase ?? "missingOrUnreadable", "acceptedSeq": status?.acceptedSeq ?? 0,
            "diagnosticPath": snapshotURL?.path ?? "unavailable"
        ])
    }

    /// 本请求在这些屏上的新运行时作废：停进程、清运行状态，过渡图保留为静态回退。
    /// 只处理所有权仍归本请求的屏，绝不碰新请求的资源。
    fileprivate func abandonSceneRuntime(_ tx: SceneHandoffTransaction, screenIDs: [String], reason: String) async {
        for screenID in screenIDs {
            guard let token = tx.tokens[screenID], sceneOwnership.isCurrent(token) else { continue }
            guard sceneOwnership.isCurrent(token) else { continue }
            if let session = sceneHandoffSessions[screenID], screenProcesses[screenID]?.pid == session.pid {
                preserveSceneHandoffFailure(tx, screenID: screenID, reason: reason)
                await stopScreenProcess(screenID)
            }
            screenRenderStates.removeValue(forKey: screenID)
            SceneTransitionPosterPresenter.shared.cancelFade(on: [screenID])
            SceneTransitionPosterPresenter.shared.reassertFront(on: [screenID])
            AppLogger.error(.wallpaper, "[SceneHandoff] 静态图已显示，动态场景加载失败", metadata: [
                "screenID": screenID,
                "requestID": tx.requestID,
                "reason": reason,
                "posterShown": SceneTransitionPosterPresenter.shared.hasPoster(on: screenID)
            ])
        }
        updateControlStateFromScreenStates()
        persistState()
    }

    /// 被更新请求取代时：只清理新请求没接管的屏；旧任务停止写状态，覆盖层留给新请求接管。
    fileprivate func abandonSupersededSceneHandoff(_ tx: SceneHandoffTransaction) async {
        let orphaned = tx.tokens.values.filter { sceneOwnership.isCurrent($0) }.map(\.screenID)
        if !orphaned.isEmpty {
            await abandonSceneRuntime(tx, screenIDs: orphaned, reason: "superseded")
        }
        endSceneHandoff(tx)
    }
}
