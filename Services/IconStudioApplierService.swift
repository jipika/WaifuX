import AppKit
import CoreGraphics
import CoreServices
import Darwin
import Foundation

// MARK: - 图片编码 & macOS Squircle 制标引擎

enum IconStudioImageEncoder {
    enum EncodeError: LocalizedError {
        case conversionFailed

        var errorDescription: String? {
            t("iconStudio.error.imageEncode")
        }
    }

    static func writePNG(_ image: NSImage, maxDimension: CGFloat = 1024, to url: URL) throws {
        let sourceSize = normalizedPixelSize(for: image)
        let maxSide = max(sourceSize.width, sourceSize.height)
        let targetSize: NSSize
        if maxSide > maxDimension, maxSide > 0 {
            let ratio = maxDimension / maxSide
            targetSize = NSSize(width: floor(sourceSize.width * ratio), height: floor(sourceSize.height * ratio))
        } else {
            targetSize = sourceSize
        }

        guard let cgImage = renderCGImage(from: image, size: targetSize) else {
            throw EncodeError.conversionFailed
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = targetSize
        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            throw EncodeError.conversionFailed
        }
        try pngData.write(to: url, options: .atomic)
    }

    static func normalizedPixelSize(for image: NSImage) -> NSSize {
        let repWidth = image.representations.map(\.pixelsWide).max() ?? 0
        let repHeight = image.representations.map(\.pixelsHigh).max() ?? 0
        let width = max(CGFloat(repWidth), image.size.width, 128)
        let height = max(CGFloat(repHeight), image.size.height, 128)
        return NSSize(width: width, height: height)
    }

    static func renderCGImage(from image: NSImage, size: NSSize) -> CGImage? {
        let width = max(1, Int(size.width.rounded()))
        let height = max(1, Int(size.height.rounded()))
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        ctx.interpolationQuality = .high
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        image.draw(
            in: NSRect(x: 0, y: 0, width: width, height: height),
            from: .zero,
            operation: .copy,
            fraction: 1.0
        )
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }
}

enum SquircleIconComposer {
    static func compose(
        sourceImage: NSImage,
        settings: SquircleComposerSettings,
        canvasPixels: CGFloat = 1024
    ) -> NSImage {
        let size = Int(canvasPixels)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return sourceImage
        }
        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        let fullRect = CGRect(x: 0, y: 0, width: canvasPixels, height: canvasPixels)
        let padding = max(0, min(0.22, settings.paddingRatio)) * canvasPixels
        let iconRect = fullRect.insetBy(dx: padding, dy: padding)
        let cornerRadius = iconRect.width * 0.2237
        let squirclePath = CGPath(
            roundedRect: iconRect,
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )

        if settings.dropShadow {
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -canvasPixels * 0.016),
                blur: canvasPixels * 0.032,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.42)
            )
            ctx.addPath(squirclePath)
            ctx.setFillColor(CGColor(red: 0.06, green: 0.06, blue: 0.09, alpha: 0.95))
            ctx.fillPath()
            ctx.restoreGState()
        }

        ctx.saveGState()
        if settings.applySquircleMask {
            ctx.addPath(squirclePath)
            ctx.clip()
        }

        drawBackground(settings.backgroundMode, sourceImage: sourceImage, in: iconRect, context: ctx)

        if let sourceCG = IconStudioImageEncoder.renderCGImage(
            from: sourceImage,
            size: IconStudioImageEncoder.normalizedPixelSize(for: sourceImage)
        ) {
            let srcW = CGFloat(sourceCG.width)
            let srcH = CGFloat(sourceCG.height)
            let fillScale = max(iconRect.width / max(1, srcW), iconRect.height / max(1, srcH)) * max(0.4, settings.scale)
            let drawW = srcW * fillScale
            let drawH = srcH * fillScale
            let drawRect = CGRect(
                x: iconRect.midX - drawW / 2,
                y: iconRect.midY - drawH / 2,
                width: drawW,
                height: drawH
            )
            ctx.draw(sourceCG, in: drawRect)
        }

        if settings.liquidGlassRim && settings.applySquircleMask {
            ctx.saveGState()
            ctx.addPath(squirclePath)
            ctx.setLineWidth(canvasPixels * 0.012)
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.28))
            ctx.strokePath()

            let sheenRect = CGRect(
                x: iconRect.minX,
                y: iconRect.midY,
                width: iconRect.width,
                height: iconRect.height * 0.5
            )
            let sheenColors = [
                CGColor(red: 1, green: 1, blue: 1, alpha: 0.0),
                CGColor(red: 1, green: 1, blue: 1, alpha: 0.14),
            ] as CFArray
            if let grad = CGGradient(colorsSpace: colorSpace, colors: sheenColors, locations: [0.0, 1.0]) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: sheenRect.midX, y: sheenRect.minY),
                    end: CGPoint(x: sheenRect.midX, y: sheenRect.maxY),
                    options: []
                )
            }
            ctx.restoreGState()
        }

        ctx.restoreGState()

        guard let output = ctx.makeImage() else { return sourceImage }
        let outRep = NSBitmapImageRep(cgImage: output)
        outRep.size = NSSize(width: canvasPixels, height: canvasPixels)
        let composed = NSImage(size: NSSize(width: canvasPixels, height: canvasPixels))
        composed.addRepresentation(outRep)
        return composed
    }

    private static func drawBackground(
        _ mode: SquircleBackgroundMode,
        sourceImage: NSImage,
        in rect: CGRect,
        context ctx: CGContext
    ) {
        switch mode {
        case .transparent:
            return
        case .darkGlass:
            let colors = [
                CGColor(red: 0.14, green: 0.14, blue: 0.22, alpha: 1),
                CGColor(red: 0.07, green: 0.07, blue: 0.11, alpha: 1),
            ] as CFArray
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: rect.midX, y: rect.maxY),
                    end: CGPoint(x: rect.midX, y: rect.minY),
                    options: []
                )
            }
        case .autoDominant:
            let color = averageColor(of: sourceImage)
            ctx.setFillColor(color)
            ctx.fill(rect)
        case .customHex(let hex):
            let nsColor = NSColor(hexString: hex) ?? NSColor(calibratedRed: 0.12, green: 0.12, blue: 0.18, alpha: 1)
            ctx.setFillColor(nsColor.cgColor)
            ctx.fill(rect)
        }
    }

    private static func averageColor(of image: NSImage) -> CGColor {
        guard let cg = IconStudioImageEncoder.renderCGImage(from: image, size: NSSize(width: 16, height: 16)),
              let ctx = CGContext(
                  data: nil,
                  width: 1,
                  height: 1,
                  bitsPerComponent: 8,
                  bytesPerRow: 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return CGColor(red: 0.12, green: 0.12, blue: 0.18, alpha: 1)
        }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let ptr = ctx.data else {
            return CGColor(red: 0.12, green: 0.12, blue: 0.18, alpha: 1)
        }
        let bytes = ptr.bindMemory(to: UInt8.self, capacity: 4)
        return CGColor(
            red: CGFloat(bytes[0]) / 255.0,
            green: CGFloat(bytes[1]) / 255.0,
            blue: CGFloat(bytes[2]) / 255.0,
            alpha: 1.0
        )
    }
}

private extension NSColor {
    convenience init?(hexString: String) {
        let cleaned = hexString.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return nil }
        self.init(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255.0,
            green: CGFloat((value >> 8) & 0xFF) / 255.0,
            blue: CGFloat(value & 0xFF) / 255.0,
            alpha: 1.0
        )
    }
}

// MARK: - 分级安全图标写入服务（绝不修改 /etc/sudoers）

enum IconStudioApplyError: LocalizedError {
    case adminCancelled
    case invalidAdminResponse
    case launchFailed(String)

    var errorDescription: String? {
        switch self {
        case .adminCancelled:
            return t("iconStudio.error.adminCancelled")
        case .invalidAdminResponse:
            return t("iconStudio.error.invalidAdminResponse")
        case .launchFailed(let msg):
            return msg
        }
    }
}

final class IconStudioApplierService: @unchecked Sendable {
    static let shared = IconStudioApplierService()

    // MARK: - App Management (TCC kTCCServiceSystemPolicyAppBundles) 权限探测与引导

    private nonisolated(unsafe) static let tccHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    }()

    private static let tccPreflight: (@convention(c) (CFString, CFDictionary?) -> Int)? = {
        guard let handle = tccHandle, let sym = dlsym(handle, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(sym, to: (@convention(c) (CFString, CFDictionary?) -> Int).self)
    }()

    private static let tccRequest: (@convention(c) (CFString, CFDictionary?, @escaping (Bool) -> Void) -> Void)? = {
        guard let handle = tccHandle, let sym = dlsym(handle, "TCCAccessRequest") else { return nil }
        return unsafeBitCast(sym, to: (@convention(c) (CFString, CFDictionary?, @escaping (Bool) -> Void) -> Void).self)
    }()

    private nonisolated(unsafe) static let skyLightHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    }()

    private nonisolated(unsafe) static let coreServicesHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_NOW)
    }()

    private nonisolated(unsafe) static let iconServicesHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/PrivateFrameworks/IconServices.framework/IconServices", RTLD_NOW)
    }()

    private static let fnNotifyByPath: (@convention(c) (UnsafePointer<UInt8>, UInt32, UInt32) -> OSStatus)? = {
        guard let handle = coreServicesHandle, let sym = dlsym(handle, "FNNotifyByPath") else { return nil }
        return unsafeBitCast(sym, to: (@convention(c) (UnsafePointer<UInt8>, UInt32, UInt32) -> OSStatus).self)
    }()

    private static let tccServiceAppBundlesName = "kTCCServiceSystemPolicyAppBundles"
    private static let appManagementSettingsURLString = "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles"

    static func appManagementPermissionStatus() -> AppManagementPermissionStatus {
        guard let preflight = tccPreflight else { return .unknown }
        // 0 = authorized, 1 = denied, 2 = notDetermined
        switch preflight(tccServiceAppBundlesName as CFString, nil) {
        case 0: return .authorized
        case 1: return .denied
        case 2: return .notDetermined
        default: return .unknown
        }
    }

    static func requestAppManagementPermission(completion: @escaping @Sendable (Bool) -> Void) {
        guard let request = tccRequest else {
            DispatchQueue.main.async { completion(false) }
            return
        }
        request(tccServiceAppBundlesName as CFString, nil) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    @MainActor
    static func openAppManagementSystemSettings() {
        guard let url = URL(string: appManagementSettingsURLString) else { return }
        NSWorkspace.shared.open(url)
    }

    static func userCacheDirectoryURL() -> URL? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let len = confstr(_CS_DARWIN_USER_CACHE_DIR, &buffer, buffer.count)
        guard len > 0 else { return nil }
        let path = buffer.withUnsafeBufferPointer { ptr -> String in
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base)
        }
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    func applyBatch(
        _ operations: [IconApplyOperation],
        refreshDockAfter: Bool
    ) async -> IconApplyBatchResult {
        guard !operations.isEmpty else {
            return IconApplyBatchResult(results: [])
        }

        var immediateResults: [IconApplyItemResult] = []
        var pendingAdminOps: [IconApplyOperation] = []

        for op in operations {
            let url = URL(fileURLWithPath: op.appPath)
            let isFolder = url.pathExtension.lowercased() != "app"
            let cap = IconStudioAppDiscoveryService.writeCapability(for: url, isFolder: isFolder)

            if cap == .sipProtected {
                immediateResults.append(IconApplyItemResult(
                    appPath: op.appPath,
                    appName: op.appName,
                    succeeded: false,
                    usedAdmin: false,
                    errorMessage: t("iconStudio.error.sipProtected")
                ))
                continue
            }

            if cap == .directWritable {
                if let directResult = tryDirectOperation(op) {
                    if directResult.succeeded {
                        immediateResults.append(directResult)
                    } else if directResult.needsAppManagementPermission {
                        // 缺少「App 管理」TCC 权限时，即使弹管理员密码也会被系统 TCC 拒绝，直接返回权限引导
                        immediateResults.append(directResult)
                    } else if !isFolder {
                        // 免密直写失败时回退到统一单次管理员授权
                        pendingAdminOps.append(op)
                    } else {
                        immediateResults.append(directResult)
                    }
                }
            } else if !isFolder {
                if Self.appManagementPermissionStatus().needsGuidance {
                    immediateResults.append(IconApplyItemResult(
                        appPath: op.appPath,
                        appName: op.appName,
                        succeeded: false,
                        usedAdmin: false,
                        errorMessage: t("iconStudio.error.appManagementRequired"),
                        needsAppManagementPermission: true
                    ))
                } else {
                    pendingAdminOps.append(op)
                }
            } else {
                immediateResults.append(IconApplyItemResult(
                    appPath: op.appPath,
                    appName: op.appName,
                    succeeded: false,
                    usedAdmin: false,
                    errorMessage: t("iconStudio.error.folderNotWritable")
                ))
            }
        }

        if !pendingAdminOps.isEmpty {
            let adminResults = await executeAdminBatch(pendingAdminOps)
            immediateResults.append(contentsOf: adminResults)
        }

        let succeededPaths = immediateResults.filter(\.succeeded).map(\.appPath)
        if !succeededPaths.isEmpty {
            await refreshIconCachesAndDock(
                forAppPaths: succeededPaths,
                restartDock: refreshDockAfter
            )
        }

        return IconApplyBatchResult(results: immediateResults)
    }

    func refreshDock() async {
        await refreshIconCachesAndDock(forAppPaths: [], restartDock: true)
    }

    /// 开源标准（IconCraft / macIconChanger）+ CoreServices 完整缓存刷新链路，无需重启目标应用：
    /// 1. touch 目标包 + LSRegisterURL(-f) 强制 LaunchServices 重索引 + FNNotifyByPath 通知 Finder/Dock
    /// 2. 先停 iconservicesagent 再删全部 4 处用户态图标缓存，防止打开句柄回写旧索引，然后再次重启 agent
    /// 3. 预热 NSWorkspace.icon(forFile:) 让新 IconServices 立刻生成新位图，并调用 ISIconCache.clear + SkyLight 刷新
    /// 4. 按需重启 Dock 后二次触发 FNNotifyByPath 与 SkyLight 通知
    func refreshIconCachesAndDock(forAppPaths appPaths: [String], restartDock: Bool) async {
        await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let ws = NSWorkspace.shared

            // 1. 强制 LaunchServices 重新注册 + 触发 CoreServices/Finder 文件系统变更通知
            for path in appPaths {
                let url = URL(fileURLWithPath: path)
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: path)
                _ = LSRegisterURL(url as CFURL, true)
                Self.notifyFinderPathChanged(path)
                Self.notifyFinderPathChanged(url.deletingLastPathComponent().path)
                ws.noteFileSystemChanged(path)
            }

            // 2. 先停止 iconservicesagent 释放 store.index 句柄，再清理全部用户态缓存（零 sudo）
            Self.runKillall("iconservicesagent", force: false)
            try? await Task.sleep(nanoseconds: 150_000_000)

            Self.clearUserIconCaches(fileManager: fm)
            Self.clearInProcessIconServicesCache()

            // 删完后再杀一次，确保 launchd 以空缓存冷启动重建索引
            Self.runKillall("iconservicesagent", force: true)
            try? await Task.sleep(nanoseconds: 250_000_000)

            // 3. 主动向新启动的 iconservicesagent 采样新图标（等价于 Cmd+左键在 Finder 触发的图标物化）
            for path in appPaths {
                let refreshed = ws.icon(forFile: path)
                _ = refreshed.cgImage(forProposedRect: nil, context: nil, hints: nil)
                Self.notifyFinderPathChanged(path)
                ws.noteFileSystemChanged(path)
            }

            Self.triggerSkyLightIconAppearanceRefresh()

            guard restartDock else { return }

            // 4. 重载 Dock 后再发一轮通知，避免冷启动瞬间读到旧渲染态
            Self.runKillall("Dock", force: false)
            try? await Task.sleep(nanoseconds: 700_000_000)

            for path in appPaths {
                Self.notifyFinderPathChanged(path)
                ws.noteFileSystemChanged(path)
            }
            Self.triggerSkyLightIconAppearanceRefresh()
        }.value
    }

    private static func notifyFinderPathChanged(_ path: String) {
        guard let fn = fnNotifyByPath, !path.isEmpty else { return }
        // kFNDirectoryModifiedMessage = 1, kNilOptions = 0
        _ = path.withCString { cStr in
            cStr.withMemoryRebound(to: UInt8.self, capacity: path.utf8.count + 1) { u8Ptr in
                fn(u8Ptr, 1, 0)
            }
        }
    }

    private static func clearUserIconCaches(fileManager fm: FileManager) {
        if let homeCaches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            for name in ["com.apple.iconservices.store", "com.apple.iconservicesagent"] {
                let target = homeCaches.appendingPathComponent(name, isDirectory: true)
                removeIfRealNode(target, fileManager: fm)
            }
        }
        if let darwinCache = userCacheDirectoryURL() {
            let dockCache = darwinCache.appendingPathComponent("com.apple.dock.iconcache")
            let iconServicesDir = darwinCache.appendingPathComponent("com.apple.iconservices", isDirectory: true)
            removeIfRealNode(dockCache, fileManager: fm)
            removeIfRealNode(iconServicesDir, fileManager: fm)
        }
    }

    private static func removeIfRealNode(_ url: URL, fileManager fm: FileManager) {
        guard let vals = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]),
              vals.isSymbolicLink != true else {
            return
        }
        try? fm.removeItem(at: url)
    }

    private static func clearInProcessIconServicesCache() {
        _ = iconServicesHandle
        guard let cls = NSClassFromString("ISIconCache") as? NSObject.Type else { return }
        let defaultSel = NSSelectorFromString("defaultIconCache")
        let clearSel = NSSelectorFromString("clear")
        guard cls.responds(to: defaultSel),
              let unmanaged = cls.perform(defaultSel) else {
            return
        }
        let cache = unmanaged.takeUnretainedValue() as AnyObject
        if cache.responds(to: clearSel) {
            _ = cache.perform(clearSel)
        }
    }

    private static func runKillall(_ processName: String, force: Bool) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        process.arguments = force ? ["-9", processName] : [processName]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
        process.waitUntilExit()
    }

    private static func triggerSkyLightIconAppearanceRefresh() {
        _ = skyLightHandle
        guard let cls = NSClassFromString("SLSIconAppearanceConfiguration") as? NSObject.Type else {
            return
        }
        let fetchSel = NSSelectorFromString("fetchCurrentIconAppearanceConfiguration")
        let saveSel = NSSelectorFromString("save")
        guard cls.responds(to: fetchSel),
              let unmanaged = cls.perform(fetchSel) else {
            return
        }
        let config = unmanaged.takeUnretainedValue() as AnyObject
        if config.responds(to: saveSel) {
            _ = config.perform(saveSel)
        }
    }

    // MARK: - Tier 1：免密直写

    func tryDirectOperation(_ op: IconApplyOperation) -> IconApplyItemResult? {
        guard Self.isValidTargetPath(op.appPath, requireAppBundle: false) else {
            return IconApplyItemResult(
                appPath: op.appPath,
                appName: op.appName,
                succeeded: false,
                usedAdmin: false,
                errorMessage: t("iconStudio.error.invalidAppPath")
            )
        }

        let isAppBundle = URL(fileURLWithPath: op.appPath).pathExtension.lowercased() == "app"
        let ws = NSWorkspace.shared
        let ok: Bool
        switch op.action {
        case .set:
            guard let imgPath = op.imagePath,
                  Self.isValidImagePath(imgPath),
                  let image = NSImage(contentsOfFile: imgPath) else {
                return IconApplyItemResult(
                    appPath: op.appPath,
                    appName: op.appName,
                    succeeded: false,
                    usedAdmin: false,
                    errorMessage: t("iconStudio.error.invalidImageAsset")
                )
            }
            // 对齐开源 fileicon / macIconChanger：传入 .excludeQuickDrawElementsIconCreationOption (2)
            ok = ws.setIcon(image, forFile: op.appPath, options: .excludeQuickDrawElementsIconCreationOption)
        case .remove:
            ok = ws.setIcon(nil, forFile: op.appPath, options: [])
        }

        guard ok else {
            let needsTCC = isAppBundle && Self.appManagementPermissionStatus().needsGuidance
            return IconApplyItemResult(
                appPath: op.appPath,
                appName: op.appName,
                succeeded: false,
                usedAdmin: false,
                errorMessage: needsTCC ? t("iconStudio.error.appManagementRequired") : t("iconStudio.error.setIconFailed"),
                needsAppManagementPermission: needsTCC
            )
        }

        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: op.appPath
        )
        ws.noteFileSystemChanged(op.appPath)

        let hasCustom = IconStudioAppDiscoveryService.hasCustomIcon(at: op.appPath)
        let verified = op.action == .remove ? !hasCustom : hasCustom
        return IconApplyItemResult(
            appPath: op.appPath,
            appName: op.appName,
            succeeded: verified,
            usedAdmin: false,
            errorMessage: verified ? nil : t("iconStudio.error.writeVerifyFailed")
        )
    }

    // MARK: - Tier 2：单次管理员弹窗批量写入（JXA）

    private func executeAdminBatch(_ ops: [IconApplyOperation]) async -> [IconApplyItemResult] {
        var validatedOps: [IconApplyOperation] = []
        var preFailed: [IconApplyItemResult] = []

        for op in ops {
            guard Self.isValidTargetPath(op.appPath, requireAppBundle: true) else {
                preFailed.append(IconApplyItemResult(
                    appPath: op.appPath,
                    appName: op.appName,
                    succeeded: false,
                    usedAdmin: false,
                    errorMessage: t("iconStudio.error.invalidAppPath")
                ))
                continue
            }
            if op.action == .set {
                guard let imgPath = op.imagePath, Self.isValidImagePath(imgPath) else {
                    preFailed.append(IconApplyItemResult(
                        appPath: op.appPath,
                        appName: op.appName,
                        succeeded: false,
                        usedAdmin: false,
                        errorMessage: t("iconStudio.error.invalidImageAsset")
                    ))
                    continue
                }
            }
            validatedOps.append(op)
        }

        guard !validatedOps.isEmpty else { return preFailed }

        let adminResults: [IconApplyItemResult] = await Task.detached(priority: .userInitiated) {
            do {
                let rawResults = try Self.runJXABatchWithAdminPrompt(validatedOps)
                let tccStatus = Self.appManagementPermissionStatus()
                return rawResults.map { item in
                    let hasCustom = IconStudioAppDiscoveryService.hasCustomIcon(at: item.appPath)
                    let matchingOp = validatedOps.first { $0.appPath == item.appPath }
                    let expectedCustom = matchingOp?.action == .set
                    let verified = item.succeeded && (hasCustom == expectedCustom)
                    let looksLikeTCCFailure = !verified && (
                        tccStatus != .authorized ||
                        (item.errorMessage?.contains("setIcon returned false") == true)
                    )
                    let resolvedMessage: String?
                    if verified {
                        resolvedMessage = nil
                    } else if looksLikeTCCFailure {
                        resolvedMessage = t("iconStudio.error.appManagementRequired")
                    } else {
                        resolvedMessage = item.errorMessage ?? t("iconStudio.error.writeVerifyFailed")
                    }
                    return IconApplyItemResult(
                        appPath: item.appPath,
                        appName: item.appName,
                        succeeded: verified,
                        usedAdmin: true,
                        errorMessage: resolvedMessage,
                        needsAppManagementPermission: looksLikeTCCFailure
                    )
                }
            } catch {
                return validatedOps.map { op in
                    IconApplyItemResult(
                        appPath: op.appPath,
                        appName: op.appName,
                        succeeded: false,
                        usedAdmin: true,
                        errorMessage: error.localizedDescription
                    )
                }
            }
        }.value

        return preFailed + adminResults
    }

    /// 供单元测试验证 JXA 执行逻辑的纯脚本构建器。
    static func buildJXABatchScript() -> String {
        """
        ObjC.import("AppKit");
        ObjC.import("Foundation");
        function run(argv) {
          const manifestPath = argv[0];
          const data = $.NSData.dataWithContentsOfFile(manifestPath);
          const raw = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding).js;
          const ops = JSON.parse(raw);
          const ws = $.NSWorkspace.sharedWorkspace;
          const fm = $.NSFileManager.defaultManager;
          const out = [];
          for (const op of ops) {
            try {
              let ok = false;
              if (op.action === "remove") {
                ok = Boolean(ws.setIconForFileOptions($(), op.appPath, 0));
              } else {
                const img = $.NSImage.alloc.initWithContentsOfFile(op.imagePath);
                if (!img || img.isNil()) {
                  out.push({ appPath: op.appPath, appName: op.appName, succeeded: false, usedAdmin: true, errorMessage: "Unable to decode icon image" });
                  continue;
                }
                ok = Boolean(ws.setIconForFileOptions(img, op.appPath, 2));
              }
              if (ok) {
                fm.setAttributesOfItemAtPathError($({ NSFileModificationDate: $.NSDate.date }), op.appPath, $());
                ws.noteFileSystemChanged(op.appPath);
              }
              out.push({ appPath: op.appPath, appName: op.appName, succeeded: ok, usedAdmin: true, errorMessage: ok ? null : "NSWorkspace.setIcon returned false" });
            } catch (e) {
              out.push({ appPath: op.appPath, appName: op.appName, succeeded: false, usedAdmin: true, errorMessage: String(e) });
            }
          }
          return JSON.stringify(out);
        }
        """
    }

    private static func runJXABatchWithAdminPrompt(_ ops: [IconApplyOperation]) throws -> [IconApplyItemResult] {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("waifux-icon-batch-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: tempDir) }

        let manifestURL = tempDir.appendingPathComponent("manifest.json")
        let scriptURL = tempDir.appendingPathComponent("apply.js")

        let manifestData = try JSONEncoder().encode(ops)
        try manifestData.write(to: manifestURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestURL.path)

        let scriptData = Data(buildJXABatchScript().utf8)
        try scriptData.write(to: scriptURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: scriptURL.path)

        let shellCmd = "/usr/bin/osascript -l JavaScript \(shellEscape(scriptURL.path)) \(shellEscape(manifestURL.path))"
        let appleScriptArg = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = "do shell script \"\(appleScriptArg)\" with administrator privileges"

        let process = Process()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", appleScript]
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            throw IconStudioApplyError.launchFailed(error.localizedDescription)
        }
        process.waitUntilExit()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""

        if process.terminationStatus != 0 {
            if errStr.contains("-128") || errStr.localizedCaseInsensitiveContains("User canceled") {
                throw IconStudioApplyError.adminCancelled
            }
            throw IconStudioApplyError.launchFailed(errStr.isEmpty ? "osascript exit \(process.terminationStatus)" : errStr)
        }

        let trimmedOut = (String(data: outData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let jsonData = trimmedOut.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([IconApplyItemResult].self, from: jsonData) else {
            throw IconStudioApplyError.invalidAdminResponse
        }
        return decoded
    }

    // MARK: - 路径白名单校验

    static func isValidTargetPath(_ path: String, requireAppBundle: Bool) -> Bool {
        guard !path.isEmpty,
              !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return false
        }
        let url = URL(fileURLWithPath: path)
        if requireAppBundle && url.pathExtension.lowercased() != "app" {
            return false
        }
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL.path
        if canonical.hasPrefix("/System/") || canonical == "/System" {
            return false
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        if let vals = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]), vals.isSymbolicLink == true {
            return false
        }
        return true
    }

    static func isValidImagePath(_ path: String) -> Bool {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return false }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return ["icns", "png", "jpg", "jpeg", "tiff", "webp", "heic"].contains(ext)
    }

    private static func shellEscape(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
