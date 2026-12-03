import Foundation

// MARK: - macOSicons 全局限流闸门
//
// 站点按 IP/Key 做突发限流（HTTP 429）。此前各通道各自为战：
// 批量 3 路并发 × 每路最多 3 别名 × 3 翻页，瞬间可打出几十个请求，
// 且 429 后 400ms 就重试、计量接口无间隔换 Key，反而加剧限流。
//
// 这里统一管两件事：
//   1. 请求最小间隔（令牌照常发放，但把突发摊平）；
//   2. 429 后的全局冷却（尊重 Retry-After，指数升级，所有通道共享）。

actor MacOSIconsRateGate {
    static let shared = MacOSIconsRateGate()

    /// 相邻请求最小间隔：约 3 req/s，低于站点突发阈值。
    private let minInterval: TimeInterval = 0.35
    private var lastStart: Date = .distantPast
    private var cooldownUntil: Date = .distantPast
    private var consecutive429 = 0

    /// 发起请求前调用：摊平突发 + 等待冷却结束。
    func waitTurn() async throws {
        while true {
            try Task.checkCancellation()
            let now = Date()
            let wait = max(cooldownUntil.timeIntervalSince(now), lastStart.addingTimeInterval(minInterval).timeIntervalSince(now))
            if wait <= 0 {
                lastStart = now
                return
            }
            try await Task.sleep(nanoseconds: UInt64(min(wait, 5) * 1_000_000_000))
        }
    }

    /// 收到 429 时调用：设置全局冷却。retryAfter 来自响应头（秒）。
    func noteRateLimited(retryAfter: TimeInterval?) {
        consecutive429 += 1
        let base = retryAfter ?? min(30, 2 * pow(2, Double(consecutive429 - 1)))
        let cooldown = max(1, min(60, base))
        cooldownUntil = max(cooldownUntil, Date().addingTimeInterval(cooldown))
    }

    /// 请求成功：清零连续 429 计数（冷却自然到期，不主动撤销）。
    func noteSuccess() {
        consecutive429 = 0
    }

    /// 解析 Retry-After：delta-seconds 或 HTTP-date。
    static func parseRetryAfter(_ value: String?) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = TimeInterval(value), seconds >= 0 {
            return seconds
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: value) {
            return max(0, date.timeIntervalSinceNow)
        }
        return nil
    }
}