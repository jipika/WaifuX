import AppKit
import ImageIO
import SwiftUI

// MARK: - 图标工坊本地图标缩略图加载器
//
// 视图 body 里禁止同步 `NSImage(contentsOf:)`：icns 全尺寸解码会卡主线程。
// 这里统一走后台 ImageIO 降采样 + 内存缓存，视图先占位后异步填充。

@MainActor
final class IconStudioThumbnailLoader {
    static let shared = IconStudioThumbnailLoader()

    private let cache = NSCache<NSString, NSImage>()
    private var inFlight: [String: Task<Void, Never>] = [:]
    private var waiters: [String: [(NSImage?) -> Void]] = [:]

    private init() {
        cache.countLimit = 512
        cache.totalCostLimit = 48 * 1024 * 1024
    }

    /// 同步取缓存；未命中返回 nil（不读盘）。
    func cachedImage(for url: URL, maxPixel: CGFloat) -> NSImage? {
        cache.object(forKey: key(url, maxPixel) as NSString)
    }

    /// 异步加载：命中缓存立即回调，否则后台解码降采样后回主线程回调。
    /// 同一 key 的并发请求合并为一次解码。
    func load(url: URL, maxPixel: CGFloat, completion: @escaping (NSImage?) -> Void) {
        let cacheKey = key(url, maxPixel)
        if let hit = cache.object(forKey: cacheKey as NSString) {
            completion(hit)
            return
        }
        waiters[cacheKey, default: []].append(completion)
        guard inFlight[cacheKey] == nil else { return }

        inFlight[cacheKey] = Task.detached(priority: .userInitiated) { [weak self] in
            let image = Self.decode(url: url, maxPixel: maxPixel)
            await MainActor.run {
                guard let self else { return }
                if let image {
                    let cost = Int(maxPixel * maxPixel * 4)
                    self.cache.setObject(image, forKey: cacheKey as NSString, cost: cost)
                }
                let callbacks = self.waiters.removeValue(forKey: cacheKey) ?? []
                self.inFlight[cacheKey] = nil
                for callback in callbacks {
                    callback(image)
                }
            }
        }
    }

    /// 目标 bundle 图标变更后清掉对应缓存（按路径前缀匹配）。
    func invalidate(pathPrefix: String) {
        // NSCache 无法枚举，直接整体清空即可（缩略图重建成本低）。
        cache.removeAllObjects()
        _ = pathPrefix
    }

    private func key(_ url: URL, _ maxPixel: CGFloat) -> String {
        "\(url.path)|\(Int(maxPixel))"
    }

    nonisolated private static func decode(url: URL, maxPixel: CGFloat) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return NSImage(contentsOf: url)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(32, Int(maxPixel)),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return NSImage(contentsOf: url)
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}

// MARK: - 异步本地文件图标视图（先占位，解码完成后填充）

struct IconStudioFileIconImage: View {
    let url: URL?
    var maxPixel: CGFloat = 256
    var placeholderSystemName: String = "app.dashed"

    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: placeholderSystemName)
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(.tertiary)
            }
        }
        .task(id: url) {
            guard let url else {
                image = nil
                return
            }
            if let hit = IconStudioThumbnailLoader.shared.cachedImage(for: url, maxPixel: maxPixel) {
                image = hit
                return
            }
            image = nil
            IconStudioThumbnailLoader.shared.load(url: url, maxPixel: maxPixel) { loaded in
                image = loaded
            }
        }
    }
}