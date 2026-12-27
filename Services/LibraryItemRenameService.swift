import Foundation

struct LibraryItemRenameResult: Codable, Sendable, Equatable {
    let itemID: String
    let newTitle: String
    let oldLocalFilePath: String?
    let newLocalFilePath: String?
    let localFileRenamed: Bool
}

enum LibraryItemRenameError: LocalizedError, Sendable {
    case emptyTitle
    case itemNotFound
    case busy(String)
    case sourceMissing(String)
    case unmanagedPath(String)
    case moveFailed(String)
    case persistenceFailed(String)
    case remoteFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyTitle:
            return t("名称不能为空")
        case .itemNotFound:
            return t("未找到要重命名的项目")
        case .busy(let message):
            return message
        case .sourceMissing(let path):
            return String(format: t("本地文件不存在，无法重命名：%@"), (path as NSString).lastPathComponent)
        case .unmanagedPath(let path):
            return String(format: t("文件不在受管理的壁纸库目录中，无法重命名本地文件：%@"), path)
        case .moveFailed(let message):
            return message
        case .persistenceFailed(let message):
            return message
        case .remoteFailed(let message):
            return message
        }
    }
}

@MainActor
final class LibraryItemRenameService {
    static let shared = LibraryItemRenameService()
    private init() {}

    static func previewLocalName(
        newTitle: String,
        itemID: String,
        currentLocalFilePath: String
    ) -> String {
        let normalized = normalizePath(currentLocalFilePath)
        if !normalized.isEmpty,
           WorkshopDownloadDeletion.rootDirectory(for: normalized, itemID: itemID) != nil {
            return WorkshopPathIdentity.formattedLocalName(
                title: newTitle,
                itemID: itemID,
                fileExtension: nil,
                isDirectory: true
            )
        }

        var isDir: ObjCBool = false
        let exists = !normalized.isEmpty && FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir)
        let treatAsDirectory: Bool
        if exists {
            treatAsDirectory = isDir.boolValue
        } else {
            treatAsDirectory = itemID.hasPrefix("workshop_") && (normalized as NSString).pathExtension.isEmpty
        }

        let ext = treatAsDirectory ? nil : URL(fileURLWithPath: normalized).pathExtension
        return WorkshopPathIdentity.formattedLocalName(
            title: newTitle,
            itemID: itemID,
            fileExtension: ext,
            isDirectory: treatAsDirectory
        )
    }

    static func isManagedLocalPath(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return false }

        let dm = DownloadPathManager.shared
        let managedRoots = [
            dm.wallpapersFolderURL,
            dm.mediaFolderURL,
            dm.rootFolderURL
        ]

        let candidateURL = URL(fileURLWithPath: trimmed)
        let candidateStd = normalizePath(candidateURL.standardizedFileURL.path)
        let candidateRes = normalizePath(candidateURL.resolvingSymlinksInPath().standardizedFileURL.path)

        for rootURL in managedRoots {
            let rootStd = normalizePath(rootURL.standardizedFileURL.path)
            let rootRes = normalizePath(rootURL.resolvingSymlinksInPath().standardizedFileURL.path)
            if candidateStd == rootStd || candidateRes == rootRes {
                return false
            }
        }

        for rootURL in managedRoots {
            let rootStd = normalizePath(rootURL.standardizedFileURL.path)
            let rootRes = normalizePath(rootURL.resolvingSymlinksInPath().standardizedFileURL.path)
            if isStrictDescendant(candidateStd, of: rootStd) || isStrictDescendant(candidateRes, of: rootRes) {
                return true
            }
        }
        return false
    }

    func renameWallpaper(
        wallpaperID: String,
        newTitle: String,
        renameLocalFile: Bool
    ) async throws -> LibraryItemRenameResult {
        let trimmedTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else {
            throw LibraryItemRenameError.emptyTitle
        }

        if BackgroundRuntimeRole.isRemoteUI {
            return try await renameViaRemoteRPC(
                operation: "library.wallpaper.rename",
                arguments: [
                    "wallpaperID": wallpaperID,
                    "newTitle": trimmedTitle,
                    "renameLocalFile": renameLocalFile
                ],
                kind: "wallpaper"
            )
        }

        let library = WallpaperLibraryService.shared
        let downloadRecord = library.downloadRecord(for: wallpaperID)
        let favoriteRecord = library.favoriteRecord(for: wallpaperID)
        guard downloadRecord != nil || favoriteRecord != nil else {
            throw LibraryItemRenameError.itemNotFound
        }

        let currentLocalPath = downloadRecord?.localFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
        try checkNotBusy(itemID: wallpaperID, localPaths: currentLocalPath.map { [$0] } ?? [])

        guard renameLocalFile,
              let rawPath = currentLocalPath,
              !rawPath.isEmpty else {
            do {
                let updated = try library.applyRenamePersistence(
                    wallpaperID: wallpaperID,
                    newTitle: trimmedTitle,
                    oldPath: nil,
                    newPath: nil
                )
                guard updated else { throw LibraryItemRenameError.itemNotFound }
            } catch let error as LibraryItemRenameError {
                throw error
            } catch {
                throw LibraryItemRenameError.persistenceFailed(error.localizedDescription)
            }

            postCommonRefreshNotifications()
            return LibraryItemRenameResult(
                itemID: wallpaperID,
                newTitle: trimmedTitle,
                oldLocalFilePath: currentLocalPath,
                newLocalFilePath: currentLocalPath,
                localFileRenamed: false
            )
        }

        let oldPath = Self.normalizePath(rawPath)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: oldPath, isDirectory: &isDir) else {
            throw LibraryItemRenameError.sourceMissing(oldPath)
        }
        guard Self.isManagedLocalPath(oldPath) else {
            throw LibraryItemRenameError.unmanagedPath(oldPath)
        }

        let sourceURL = URL(fileURLWithPath: oldPath, isDirectory: isDir.boolValue)
        let fileExt = isDir.boolValue ? nil : sourceURL.pathExtension
        let moveOutcome = try performSafeLocalMove(
            sourceURL: sourceURL,
            newTitle: trimmedTitle,
            itemID: wallpaperID,
            fileExtension: fileExt,
            isDirectory: isDir.boolValue
        )

        let newPath = Self.normalizePath(moveOutcome.destinationURL.path)
        do {
            let updated = try library.applyRenamePersistence(
                wallpaperID: wallpaperID,
                newTitle: trimmedTitle,
                oldPath: moveOutcome.didMove ? oldPath : nil,
                newPath: moveOutcome.didMove ? newPath : nil
            )
            guard updated else {
                if moveOutcome.didMove {
                    rollbackFileMove(from: moveOutcome.destinationURL, backTo: sourceURL, isDirectory: isDir.boolValue)
                }
                throw LibraryItemRenameError.itemNotFound
            }
        } catch let error as LibraryItemRenameError {
            if moveOutcome.didMove {
                rollbackFileMove(from: moveOutcome.destinationURL, backTo: sourceURL, isDirectory: isDir.boolValue)
            }
            throw error
        } catch {
            if moveOutcome.didMove {
                rollbackFileMove(from: moveOutcome.destinationURL, backTo: sourceURL, isDirectory: isDir.boolValue)
            }
            throw LibraryItemRenameError.persistenceFailed(error.localizedDescription)
        }

        if moveOutcome.didMove && oldPath != newPath {
            migrateSidecarsAndCaches(
                itemID: wallpaperID,
                pathPairs: [(oldPath, newPath)],
                includeWorkshopDesignSidecars: false
            )
            syncRuntimeManagers(
                itemID: wallpaperID,
                kind: "wallpaper",
                oldRootPath: oldPath,
                newRootPath: newPath,
                additionalPathPairs: []
            )
        }

        postCommonRefreshNotifications()
        return LibraryItemRenameResult(
            itemID: wallpaperID,
            newTitle: trimmedTitle,
            oldLocalFilePath: oldPath,
            newLocalFilePath: newPath,
            localFileRenamed: moveOutcome.didMove
        )
    }

    func renameMedia(
        itemID: String,
        newTitle: String,
        renameLocalFile: Bool
    ) async throws -> LibraryItemRenameResult {
        let trimmedTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else {
            throw LibraryItemRenameError.emptyTitle
        }

        if BackgroundRuntimeRole.isRemoteUI {
            return try await renameViaRemoteRPC(
                operation: "library.media.rename",
                arguments: [
                    "itemID": itemID,
                    "newTitle": trimmedTitle,
                    "renameLocalFile": renameLocalFile
                ],
                kind: "media"
            )
        }

        let library = MediaLibraryService.shared
        let downloadRecord = library.downloadRecord(for: itemID)
        let favoriteRecord = library.favoriteRecord(for: itemID)
        let hasRecent = library.recentItems.contains(where: { $0.id == itemID })
        guard downloadRecord != nil || favoriteRecord != nil || hasRecent else {
            throw LibraryItemRenameError.itemNotFound
        }

        let currentLocalPath = downloadRecord?.localFilePath.trimmingCharacters(in: .whitespacesAndNewlines)

        guard renameLocalFile,
              let rawPath = currentLocalPath,
              !rawPath.isEmpty else {
            try checkNotBusy(itemID: itemID, localPaths: currentLocalPath.map { [$0] } ?? [])
            do {
                let updated = try library.applyRenamePersistence(
                    itemID: itemID,
                    newTitle: trimmedTitle,
                    oldRootPath: nil,
                    newRootPath: nil,
                    updatedSceneAnalysisID: nil,
                    updatedWebAnalysisID: nil,
                    updatedContentRootPath: nil
                )
                guard updated else { throw LibraryItemRenameError.itemNotFound }
            } catch let error as LibraryItemRenameError {
                throw error
            } catch {
                throw LibraryItemRenameError.persistenceFailed(error.localizedDescription)
            }

            postCommonRefreshNotifications()
            return LibraryItemRenameResult(
                itemID: itemID,
                newTitle: trimmedTitle,
                oldLocalFilePath: currentLocalPath,
                newLocalFilePath: currentLocalPath,
                localFileRenamed: false
            )
        }

        let oldLocalFilePath = Self.normalizePath(rawPath)
        let target = resolveMediaMoveTarget(itemID: itemID, localFilePath: oldLocalFilePath)

        guard FileManager.default.fileExists(atPath: target.outerPath) else {
            throw LibraryItemRenameError.sourceMissing(target.outerPath)
        }
        guard Self.isManagedLocalPath(target.outerPath) else {
            throw LibraryItemRenameError.unmanagedPath(target.outerPath)
        }

        let sourceOuterURL = URL(fileURLWithPath: target.outerPath, isDirectory: target.isDirectory)
        let oldProjectRootPath: String? = target.isWorkshopDirectory
            ? Self.normalizePath(WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: sourceOuterURL).standardizedFileURL.path)
            : nil

        var busyPaths = [oldLocalFilePath, target.outerPath]
        if let oldProjectRootPath { busyPaths.append(oldProjectRootPath) }
        try checkNotBusy(itemID: itemID, localPaths: busyPaths)

        let fileExt = target.isDirectory ? nil : sourceOuterURL.pathExtension
        let moveOutcome = try performSafeLocalMove(
            sourceURL: sourceOuterURL,
            newTitle: trimmedTitle,
            itemID: itemID,
            fileExtension: fileExt,
            isDirectory: target.isDirectory
        )

        let newOuterURL = moveOutcome.destinationURL
        let newOuterPath = Self.normalizePath(newOuterURL.path)

        // 若为 Workshop 目录，同步更新 project.json 的 "title"（保留 workshopid 等其它字段）并留存原字节以便回滚
        var modifiedProjectJSONURL: URL?
        var originalProjectJSONData: Data?
        var updatedSceneAnalysisID: UUID?
        var updatedWebAnalysisID: UUID?
        var updatedContentRootPath: String?

        if target.isWorkshopDirectory {
            let newProjectRootURL = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: newOuterURL).standardizedFileURL
            updatedContentRootPath = Self.normalizePath(newProjectRootURL.path)

            let projectJSONURL = newProjectRootURL.appendingPathComponent("project.json")
            if FileManager.default.fileExists(atPath: projectJSONURL.path),
               let origData = try? Data(contentsOf: projectJSONURL),
               var json = (try? JSONSerialization.jsonObject(with: origData)) as? [String: Any] {
                let currentJSONTitle = (json["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if currentJSONTitle != trimmedTitle {
                    json["title"] = trimmedTitle
                    if let updatedData = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
                        do {
                            try updatedData.write(to: projectJSONURL, options: .atomic)
                            modifiedProjectJSONURL = projectJSONURL
                            originalProjectJSONData = origData
                        } catch {
                            AppLogger.warn(.general, "Failed to update project.json title during rename", metadata: [
                                "itemID": itemID,
                                "path": projectJSONURL.path,
                                "error": error.localizedDescription
                            ])
                        }
                    }
                }
            }

            updatedSceneAnalysisID = SceneBakeEligibilityAnalyzer.stableAnalysisId(for: newProjectRootURL)
            updatedWebAnalysisID = WebOfflineBakeService.stableAnalysisId(for: newProjectRootURL)
        }

        func rollbackAllDiskChanges() {
            if let projURL = modifiedProjectJSONURL, let origData = originalProjectJSONData {
                try? origData.write(to: projURL, options: .atomic)
            }
            if moveOutcome.didMove {
                rollbackFileMove(from: newOuterURL, backTo: sourceOuterURL, isDirectory: target.isDirectory)
            }
        }

        do {
            let updated = try library.applyRenamePersistence(
                itemID: itemID,
                newTitle: trimmedTitle,
                oldRootPath: moveOutcome.didMove ? target.outerPath : nil,
                newRootPath: moveOutcome.didMove ? newOuterPath : nil,
                updatedSceneAnalysisID: updatedSceneAnalysisID,
                updatedWebAnalysisID: updatedWebAnalysisID,
                updatedContentRootPath: updatedContentRootPath
            )
            guard updated else {
                rollbackAllDiskChanges()
                throw LibraryItemRenameError.itemNotFound
            }
        } catch let error as LibraryItemRenameError {
            rollbackAllDiskChanges()
            throw error
        } catch {
            rollbackAllDiskChanges()
            throw LibraryItemRenameError.persistenceFailed(error.localizedDescription)
        }

        let newLocalFilePath: String
        if moveOutcome.didMove {
            newLocalFilePath = WorkshopPathIdentity.replacingPathPrefix(
                oldLocalFilePath,
                from: target.outerPath,
                to: newOuterPath
            ) ?? newOuterPath
        } else {
            newLocalFilePath = oldLocalFilePath
        }

        if moveOutcome.didMove && target.outerPath != newOuterPath {
            var pairs: [(String, String)] = [(target.outerPath, newOuterPath)]
            if oldLocalFilePath != target.outerPath && oldLocalFilePath != newLocalFilePath {
                pairs.append((oldLocalFilePath, newLocalFilePath))
            }
            if let oldProjectRootPath,
               let newProjectRootPath = updatedContentRootPath,
               oldProjectRootPath != target.outerPath,
               oldProjectRootPath != oldLocalFilePath,
               oldProjectRootPath != newProjectRootPath {
                pairs.append((oldProjectRootPath, newProjectRootPath))
            }

            migrateSidecarsAndCaches(
                itemID: itemID,
                pathPairs: pairs,
                includeWorkshopDesignSidecars: true
            )
            syncRuntimeManagers(
                itemID: itemID,
                kind: "media",
                oldRootPath: target.outerPath,
                newRootPath: newOuterPath,
                additionalPathPairs: Array(pairs.dropFirst())
            )
        }

        postCommonRefreshNotifications()
        return LibraryItemRenameResult(
            itemID: itemID,
            newTitle: trimmedTitle,
            oldLocalFilePath: oldLocalFilePath,
            newLocalFilePath: newLocalFilePath,
            localFileRenamed: moveOutcome.didMove
        )
    }

    // MARK: - Remote UI RPC

    private func renameViaRemoteRPC(
        operation: String,
        arguments: [String: Any],
        kind: String
    ) async throws -> LibraryItemRenameResult {
        let encoded: Data
        do {
            encoded = try BackgroundPropertyList.encode(arguments)
        } catch {
            throw LibraryItemRenameError.remoteFailed(error.localizedDescription)
        }

        let result: LibraryItemRenameResult
        do {
            result = try await BackgroundRuntimeBridge.requestCodable(
                operation,
                arguments: encoded,
                resultKey: "result",
                as: LibraryItemRenameResult.self
            )
        } catch {
            throw LibraryItemRenameError.remoteFailed(error.localizedDescription)
        }

        try? await BackgroundRuntimeBridge.refreshLibrarySnapshot()

        if result.localFileRenamed,
           let rawOld = result.oldLocalFilePath,
           let rawNew = result.newLocalFilePath {
            let oldPath = Self.normalizePath(rawOld)
            let newPath = Self.normalizePath(rawNew)
            if !oldPath.isEmpty && !newPath.isEmpty && oldPath != newPath {
                let oldOuter = WorkshopDownloadDeletion.rootDirectory(for: oldPath, itemID: result.itemID)
                    .map(Self.normalizePath) ?? oldPath
                let newOuter = WorkshopDownloadDeletion.rootDirectory(for: newPath, itemID: result.itemID)
                    .map(Self.normalizePath) ?? newPath

                var pairs: [(String, String)] = [(oldOuter, newOuter)]
                if oldPath != oldOuter && newPath != newOuter {
                    pairs.append((oldPath, newPath))
                }

                for (oldP, newP) in pairs {
                    LibraryMediaThumbnailCache.shared.invalidateForRename(
                        itemID: result.itemID,
                        oldPath: oldP,
                        newPath: newP
                    )
                    LocalImageThumbnailCache.shared.migratePath(from: oldP, to: newP)
                    FileExistenceCache.shared.invalidate(atPath: oldP)
                    FileExistenceCache.shared.invalidate(atPath: newP)
                }

                VideoWallpaperManager.shared.updateItemPath(from: oldOuter, to: newOuter)
                WallpaperEngineXBridge.shared.updateItemPath(from: oldOuter, to: newOuter)
                StaticImageWallpaperOverlayManager.shared.updateItemPath(from: oldOuter, to: newOuter)
                DesktopWallpaperSyncManager.shared.updateItemPath(from: oldOuter, to: newOuter)
                LockScreenWallpaperService.shared.updateItemPath(from: oldOuter, to: newOuter)

                NotificationCenter.default.post(
                    name: .libraryItemPathDidChange,
                    object: nil,
                    userInfo: [
                        LibraryItemPathChangeUserInfoKey.oldPath: oldOuter,
                        LibraryItemPathChangeUserInfoKey.newPath: newOuter,
                        LibraryItemPathChangeUserInfoKey.itemID: result.itemID,
                        LibraryItemPathChangeUserInfoKey.kind: kind
                    ]
                )
            }
        }

        NotificationCenter.default.post(name: .managedLibraryContentsChanged, object: nil)
        return result
    }

    // MARK: - Concurrency Busy Checks

    private func checkNotBusy(itemID: String, localPaths: [String]) throws {
        if DirectoryMigrationService.shared.isMigrating {
            throw LibraryItemRenameError.busy(t("目录迁移正在进行，请等待完成后再重命名"))
        }

        if DownloadTaskService.shared.activeTasks.contains(where: { $0.id == itemID || $0.itemID == itemID }) {
            throw LibraryItemRenameError.busy(t("该项目正在下载中，请等待完成后再重命名"))
        }

        let normalizedPaths = Set(localPaths.map(Self.normalizePath).filter { !$0.isEmpty })

        let bakeBusy = SceneOfflineBakeProgressTracker.shared.entries.contains { entry in
            if entry.itemID == itemID {
                return true
            }
            if let root = entry.persistentJob?.contentRootPath {
                let normalizedRoot = Self.normalizePath(root)
                return normalizedPaths.contains { path in
                    normalizedRoot == path
                        || Self.isStrictDescendant(normalizedRoot, of: path)
                        || Self.isStrictDescendant(path, of: normalizedRoot)
                }
            }
            return false
        }
        if bakeBusy || WallpaperTimeVariantScheduler.shared.batchProgress[itemID] != nil {
            throw LibraryItemRenameError.busy(t("该项目正在离线烘焙中，请等待完成后再重命名"))
        }

        for path in normalizedPaths {
            if VideoOptimizationQueueService.shared.isPathBusy(path) {
                throw LibraryItemRenameError.busy(t("该视频正在优化队列中处理，请等待完成后再重命名"))
            }
        }
    }

    // MARK: - Target Resolution

    private struct MediaMoveTarget {
        let outerPath: String
        let isDirectory: Bool
        let isWorkshopDirectory: Bool
    }

    private func resolveMediaMoveTarget(itemID: String, localFilePath: String) -> MediaMoveTarget {
        if let workshopRoot = WorkshopDownloadDeletion.rootDirectory(for: localFilePath, itemID: itemID) {
            return MediaMoveTarget(
                outerPath: Self.normalizePath(workshopRoot),
                isDirectory: true,
                isWorkshopDirectory: true
            )
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: localFilePath, isDirectory: &isDir) {
            if isDir.boolValue {
                let dirURL = URL(fileURLWithPath: localFilePath, isDirectory: true)
                let resolvedProject = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: dirURL)
                    .appendingPathComponent("project.json").path
                let isWorkshop = itemID.hasPrefix("workshop_") || fm.fileExists(atPath: resolvedProject)
                return MediaMoveTarget(
                    outerPath: localFilePath,
                    isDirectory: true,
                    isWorkshopDirectory: isWorkshop
                )
            }

            // 兜底：若为 workshop_ 条目且 localFilePath 指向 Media/<folder>/ 内文件
            if itemID.hasPrefix("workshop_") {
                let mediaRoot = Self.normalizePath(DownloadPathManager.shared.mediaFolderURL.standardizedFileURL.path)
                let parentURL = URL(fileURLWithPath: localFilePath).deletingLastPathComponent()
                let parentPath = Self.normalizePath(parentURL.standardizedFileURL.path)
                let grandParentPath = Self.normalizePath(parentURL.deletingLastPathComponent().standardizedFileURL.path)
                if grandParentPath == mediaRoot,
                   fm.fileExists(atPath: parentURL.appendingPathComponent("project.json").path) {
                    return MediaMoveTarget(
                        outerPath: parentPath,
                        isDirectory: true,
                        isWorkshopDirectory: true
                    )
                }
            }

            return MediaMoveTarget(
                outerPath: localFilePath,
                isDirectory: false,
                isWorkshopDirectory: false
            )
        }

        return MediaMoveTarget(
            outerPath: localFilePath,
            isDirectory: false,
            isWorkshopDirectory: false
        )
    }

    // MARK: - APFS Safe Move & Rollback

    private struct MoveOutcome {
        let destinationURL: URL
        let didMove: Bool
    }

    private func performSafeLocalMove(
        sourceURL: URL,
        newTitle: String,
        itemID: String,
        fileExtension: String?,
        isDirectory: Bool
    ) throws -> MoveOutcome {
        let fm = FileManager.default
        let parentURL = sourceURL.deletingLastPathComponent()
        let desiredName = WorkshopPathIdentity.formattedLocalName(
            title: newTitle,
            itemID: itemID,
            fileExtension: fileExtension,
            isDirectory: isDirectory
        )
        let initialTargetURL = parentURL.appendingPathComponent(desiredName, isDirectory: isDirectory)
        let normalizedSource = Self.normalizePath(sourceURL.path)
        let normalizedInitial = Self.normalizePath(initialTargetURL.path)

        // 1. 名称与大小写完全一致，无需物理移动
        if normalizedSource == normalizedInitial {
            return MoveOutcome(destinationURL: sourceURL, didMove: false)
        }

        // 2. APFS 仅大小写变更：两步经同级隐藏临时名中转，避免大小写不敏感卷报错或覆盖
        if normalizedSource.lowercased() == normalizedInitial.lowercased() {
            let tempURL = parentURL.appendingPathComponent(".\(UUID().uuidString).wxrename", isDirectory: isDirectory)
            do {
                try fm.moveItem(at: sourceURL, to: tempURL)
            } catch {
                throw LibraryItemRenameError.moveFailed(
                    String(format: t("重命名本地文件失败：%@"), error.localizedDescription)
                )
            }
            do {
                try fm.moveItem(at: tempURL, to: initialTargetURL)
                return MoveOutcome(destinationURL: initialTargetURL, didMove: true)
            } catch {
                try? fm.moveItem(at: tempURL, to: sourceURL)
                throw LibraryItemRenameError.moveFailed(
                    String(format: t("重命名本地文件失败：%@"), error.localizedDescription)
                )
            }
        }

        // 3. 常规移动 + 同名碰撞自动追加 (2)...(99)，绝不覆盖已有文件
        var chosenTargetURL = initialTargetURL
        if fm.fileExists(atPath: chosenTargetURL.path) {
            var foundSlot: URL?
            for collisionIndex in 2...99 {
                let candidateName = WorkshopPathIdentity.formattedLocalName(
                    title: newTitle,
                    itemID: itemID,
                    fileExtension: fileExtension,
                    isDirectory: isDirectory,
                    collisionIndex: collisionIndex
                )
                let candidateURL = parentURL.appendingPathComponent(candidateName, isDirectory: isDirectory)
                let normalizedCandidate = Self.normalizePath(candidateURL.path)
                if normalizedCandidate == normalizedSource {
                    return MoveOutcome(destinationURL: sourceURL, didMove: false)
                }
                if !fm.fileExists(atPath: candidateURL.path) {
                    foundSlot = candidateURL
                    break
                }
            }
            guard let resolved = foundSlot else {
                throw LibraryItemRenameError.moveFailed(t("目标位置已存在同名文件，无法生成唯一文件名"))
            }
            chosenTargetURL = resolved
        }

        do {
            try fm.moveItem(at: sourceURL, to: chosenTargetURL)
            return MoveOutcome(destinationURL: chosenTargetURL, didMove: true)
        } catch {
            throw LibraryItemRenameError.moveFailed(
                String(format: t("重命名本地文件失败：%@"), error.localizedDescription)
            )
        }
    }

    private func rollbackFileMove(from currentURL: URL, backTo originalURL: URL, isDirectory: Bool) {
        let fm = FileManager.default
        let currentNorm = Self.normalizePath(currentURL.path)
        let originalNorm = Self.normalizePath(originalURL.path)
        guard currentNorm != originalNorm else { return }

        if currentNorm.lowercased() == originalNorm.lowercased() {
            let tempURL = currentURL.deletingLastPathComponent()
                .appendingPathComponent(".\(UUID().uuidString).wxrollback", isDirectory: isDirectory)
            do {
                try fm.moveItem(at: currentURL, to: tempURL)
                try fm.moveItem(at: tempURL, to: originalURL)
            } catch {
                AppLogger.error(.general, "Failed to roll back case-only file rename", metadata: [
                    "from": currentURL.path,
                    "to": originalURL.path,
                    "error": error.localizedDescription
                ])
            }
            return
        }

        do {
            try fm.moveItem(at: currentURL, to: originalURL)
        } catch {
            AppLogger.error(.general, "Failed to roll back file rename", metadata: [
                "from": currentURL.path,
                "to": originalURL.path,
                "error": error.localizedDescription
            ])
        }
    }

    // MARK: - Post-Persistence Migration & Runtime Sync

    private func migrateSidecarsAndCaches(
        itemID: String,
        pathPairs: [(String, String)],
        includeWorkshopDesignSidecars: Bool
    ) {
        for (oldPath, newPath) in pathPairs where oldPath != newPath {
            if includeWorkshopDesignSidecars {
                SceneWallpaperDesignService.migratePath(from: oldPath, to: newPath)
                WebWallpaperDesignService.shared.migratePath(from: oldPath, to: newPath)
                SceneWallpaperPropertiesService.migratePath(from: oldPath, to: newPath)
                SceneConfigOverrideService.migratePath(from: oldPath, to: newPath)
            }
            VideoOptimizationQueueService.shared.migrateVideoPath(from: oldPath, to: newPath)
            VideoThumbnailCache.shared.migrateSinglePath(from: oldPath, to: newPath)
            LocalImageThumbnailCache.shared.migratePath(from: oldPath, to: newPath)
            LibraryMediaThumbnailCache.shared.invalidateForRename(
                itemID: itemID,
                oldPath: oldPath,
                newPath: newPath
            )
        }
    }

    private func syncRuntimeManagers(
        itemID: String,
        kind: String,
        oldRootPath: String,
        newRootPath: String,
        additionalPathPairs: [(String, String)]
    ) {
        let userLibraryPairs = [(oldRootPath, newRootPath)] + additionalPathPairs
        Task {
            for (oldP, newP) in userLibraryPairs where oldP != newP {
                await UserLibrary.shared.updatePath(from: oldP, to: newP)
            }
        }

        VideoWallpaperManager.shared.updateItemPath(from: oldRootPath, to: newRootPath)
        WallpaperEngineXBridge.shared.updateItemPath(from: oldRootPath, to: newRootPath)
        StaticImageWallpaperOverlayManager.shared.updateItemPath(from: oldRootPath, to: newRootPath)
        DesktopWallpaperSyncManager.shared.updateItemPath(from: oldRootPath, to: newRootPath)
        LockScreenWallpaperService.shared.updateItemPath(from: oldRootPath, to: newRootPath)

        NotificationCenter.default.post(
            name: .libraryItemPathDidChange,
            object: nil,
            userInfo: [
                LibraryItemPathChangeUserInfoKey.oldPath: oldRootPath,
                LibraryItemPathChangeUserInfoKey.newPath: newRootPath,
                LibraryItemPathChangeUserInfoKey.itemID: itemID,
                LibraryItemPathChangeUserInfoKey.kind: kind
            ]
        )
    }

    private func postCommonRefreshNotifications() {
        _ = ScreenSaverService.shared.syncFromDesktop(reason: "libraryItemRenamed")
        NotificationCenter.default.post(name: .managedLibraryContentsChanged, object: nil)
    }

    // MARK: - Path Normalization Helpers

    private static func normalizePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var standardized = (trimmed as NSString).standardizingPath
        while standardized.count > 1 && standardized.hasSuffix("/") {
            standardized.removeLast()
        }
        return standardized
    }

    private static func isStrictDescendant(_ candidate: String, of root: String) -> Bool {
        guard !candidate.isEmpty, !root.isEmpty, candidate != root else { return false }
        let prefix = root == "/" ? "/" : root + "/"
        return candidate.hasPrefix(prefix)
    }
}
