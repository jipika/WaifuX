import Foundation
import CoreGraphics
import ImageIO

// MARK: - 资源定位与图片解码（无 AppKit 依赖，macOS 14+）

public enum DeskStudioAssets {
    public static let folderName = "DeskStudio"

    /// 运行时解析顺序：
    /// 1) Bundle.main 资源 DeskStudio/<name>（Contents/Resources/Resources/DeskStudio 通过 Resources 文件夹引用复制）
    /// 2) Bundle.main 资源 Resources/DeskStudio/<name>
    /// 3) Bundle(for: BundleToken.self) 同级（测试 bundle 场景）
    /// 4) 环境变量 WAIFUX_DESK_RESOURCE_DIR 指定的目录（离线 harness / 回归）
    /// 5) 当前工作目录与可执行文件所在目录向上回溯的 Resources/DeskStudio
    public static let imageExtensions = ["png", "jpg", "jpeg", "webp", "heic", "heif", "tif", "tiff"]

    public static func url(forResource name: String, ext: String? = nil) -> URL? {
        if let ext {
            let fileName = "\(name).\(ext)"
            for dir in candidateDirectories() {
                let candidate = dir.appendingPathComponent(fileName)
                if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            }
            return nil
        }
        // 无扩展名：先按原名查找；再按常见图片扩展名回退（缩略图/画作以裸名引用）。
        var names = [name]
        if (name as NSString).pathExtension.isEmpty {
            names.append(contentsOf: imageExtensions.map { "\(name).\($0)" })
        }
        for dir in candidateDirectories() {
            for fileName in names {
                let candidate = dir.appendingPathComponent(fileName)
                if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            }
        }
        return nil
    }

    public static func candidateDirectories() -> [URL] {
        var dirs: [URL] = []
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["WAIFUX_DESK_RESOURCE_DIR"], !env.isEmpty {
            dirs.append(URL(fileURLWithPath: env, isDirectory: true))
        }
        if let res = Bundle.main.resourceURL {
            dirs.append(res.appendingPathComponent("Resources/\(folderName)", isDirectory: true))
            dirs.append(res.appendingPathComponent("Resources/Resources/\(folderName)", isDirectory: true))
            dirs.append(res.appendingPathComponent(folderName, isDirectory: true))
        }
        if let direct = Bundle.main.url(forResource: folderName, withExtension: nil) {
            dirs.append(direct)
        }
        // 源码树兜底：可执行文件 / cwd 向上回溯
        var roots: [URL] = []
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        roots.append(cwd)
        roots.append(Bundle.main.bundleURL)
        if let exec = Bundle.main.executableURL {
            roots.append(exec.deletingLastPathComponent())
        }
        var seen = Set<String>()
        for root in roots {
            var cur = root
            for _ in 0..<8 {
                let candidate = cur.appendingPathComponent("Resources/\(folderName)", isDirectory: true)
                if !seen.contains(candidate.path) {
                    seen.insert(candidate.path)
                    dirs.append(candidate)
                }
                let parent = cur.deletingLastPathComponent()
                if parent.path == cur.path { break }
                cur = parent
            }
        }
        return dirs
    }

    /// 用 ImageIO 解码并可选降采样到指定最大像素（nil = 原尺寸）。
    public static func loadCGImage(at url: URL, maxPixelSize: Int? = nil) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return decode(source: src, maxPixelSize: maxPixelSize)
    }

    public static func decode(data: Data, maxPixelSize: Int? = nil) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return decode(source: src, maxPixelSize: maxPixelSize)
    }

    public static func decode(source: CGImageSource, maxPixelSize: Int? = nil) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize ?? max(CGImageSourceCopyPropertiesAtIndex(source, 0, nil).flatMap { ($0 as NSDictionary)[kCGImagePropertyPixelWidth] as? Int } ?? 4096, 4096),
        ]
        if let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return thumb
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// 校验图片可解码（不保留内存）。
    public static func isDecodableImage(at url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        let count = CGImageSourceGetCount(src)
        guard count > 0 else { return false }
        // 尝试小尺寸解码，排除伪装扩展名/损坏文件
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 64,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) != nil
    }

    private final class BundleToken {}
}
