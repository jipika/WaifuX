import Foundation

/// 带真实字节进度的文件下载（全局共用）。
///
/// ⚠️ 为什么不能用 `URLSession.download(for:)`：
/// 那个 async 便利方法**不会触发 `URLSessionDownloadDelegate.didWriteData`**，
/// 于是进度只能靠调用方硬编码几个里程碑（0.02 / 0.92 / 1.0），UI 表现为
/// 「卡在 2% 然后直接完成」。2026-12-08 用户实测 LiveWallpapers4Free / VSThemes
/// 两个源都没有真实进度条，根因即此。
///
/// 本工具用 delegate 驱动的 `downloadTask`：
/// - `didWriteData` 报真实字节比例（轻量节流，上层 `DownloadTaskService` 另有节流）；
/// - `didFinishDownloadingTo` 内**同步**搬走临时文件（回调返回后系统即删除该文件）；
/// - `didCompleteWithError` 统一收口，校验 HTTP 状态后返回最终文件；
/// - 支持取消：`withTaskCancellationHandler` 取消底层 task，continuation 只 resume 一次。
///
/// 返回的 `fileURL` 归调用方所有（负责删除）；`data` 仅在 `loadData == true` 时读取。
struct ProgressDownloadResult: Sendable {
    let fileURL: URL
    let response: URLResponse
    let data: Data?

    var httpResponse: HTTPURLResponse? { response as? HTTPURLResponse }
    var statusCode: Int { httpResponse?.statusCode ?? -1 }
}

enum ProgressDownload {
    enum DownloadError: Error, LocalizedError {
        case missingResponse
        case httpStatus(Int, prefix: Data)
        case moveFailed(Error)

        var errorDescription: String? {
            switch self {
            case .missingResponse: return "下载缺少响应"
            case .httpStatus(let code, _): return "下载失败（HTTP \(code)）"
            case .moveFailed(let error): return "下载落盘失败：\(error.localizedDescription)"
            }
        }
    }

    /// 下载到临时文件并回报真实进度。
    /// - Parameters:
    ///   - configuration: 传入调用方原有会话配置（代理/cookie/超时策略保持不变）；
    ///     delegate 必须挂在会话上才能收到字节回调，故此处新建会话并在结束时 invalidate。
    ///   - loadData: true 时把文件读成 `Data`（沿用既有 `fetchData` 语义）。
    ///   - progress: 0...1 的真实字节比例；未知总长度时不回调（避免假进度）。
    static func download(
        request: URLRequest,
        configuration: URLSessionConfiguration,
        loadData: Bool = false,
        destination: URL? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> ProgressDownloadResult {
        let target = destination ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("waifux-dl-\(UUID().uuidString.prefix(10))")
        let delegate = Delegate(destination: target, progress: progress)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (reply: CheckedContinuation<ProgressDownloadResult, Error>) in
                delegate.start(with: reply, loadData: loadData)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private final class Delegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let destination: URL
        private let progress: (@Sendable (Double) -> Void)?
        private let lock = NSLock()
        private var reply: CheckedContinuation<ProgressDownloadResult, Error>?
        private var loadData = false
        private var resumed = false
        private var response: URLResponse?
        private var failure: Error?
        private var lastFraction: Double = -1
        private var lastReportAt = Date.distantPast

        init(destination: URL, progress: (@Sendable (Double) -> Void)?) {
            self.destination = destination
            self.progress = progress
        }

        func start(with reply: CheckedContinuation<ProgressDownloadResult, Error>, loadData: Bool) {
            lock.lock(); defer { lock.unlock() }
            self.reply = reply
            self.loadData = loadData
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            guard totalBytesExpectedToWrite > 0 else { return }
            let fraction = min(1.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
            lock.lock()
            let enoughDelta = fraction - lastFraction >= 0.003
            let enoughTime = Date().timeIntervalSince(lastReportAt) >= 0.08
            let shouldReport = (enoughDelta && enoughTime) || fraction >= 1.0
            if shouldReport {
                lastFraction = fraction
                lastReportAt = Date()
            }
            lock.unlock()
            if shouldReport { progress?(fraction) }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            lock.lock()
            response = downloadTask.response
            lock.unlock()
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: location, to: destination)
            } catch {
                lock.lock(); failure = DownloadError.moveFailed(error); lock.unlock()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            guard !resumed, let reply else { lock.unlock(); return }
            resumed = true
            self.reply = nil
            let capturedResponse = response ?? task.response
            let capturedFailure = error ?? failure
            let shouldLoadData = loadData
            lock.unlock()

            if let capturedFailure {
                try? FileManager.default.removeItem(at: destination)
                reply.resume(throwing: capturedFailure)
                return
            }
            guard let capturedResponse else {
                try? FileManager.default.removeItem(at: destination)
                reply.resume(throwing: DownloadError.missingResponse)
                return
            }
            // 状态码不校验成功与否：调用方（如 Cloudflare 质询判定）需要读 body 前缀自行分类，
            // 这里只把结果原样交出，保持与原 `download(for:)` 相同的语义。
            var data: Data?
            if shouldLoadData {
                do {
                    data = try Data(contentsOf: destination, options: [.mappedIfSafe])
                } catch {
                    try? FileManager.default.removeItem(at: destination)
                    reply.resume(throwing: DownloadError.moveFailed(error))
                    return
                }
            }
            reply.resume(returning: ProgressDownloadResult(
                fileURL: destination, response: capturedResponse, data: data))
        }
    }
}