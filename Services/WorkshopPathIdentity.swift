import Foundation
import CryptoKit

extension Notification.Name {
    static let libraryItemPathDidChange = Notification.Name("WaifuX.libraryItemPathDidChange")
}

enum LibraryItemPathChangeUserInfoKey {
    static let oldPath = "oldPath"
    static let newPath = "newPath"
    static let itemID = "itemID"
    static let kind = "kind"
}

enum WorkshopPathIdentity {
    private static let fallbackBaseName = "Wallpaper"
    private static let forbiddenFilenameScalars: Set<Unicode.Scalar> = [
        "/", ":", "\\", "*", "?", "\"", "<", ">", "|"
    ]

    static func sanitizedBaseName(from title: String, maxUTF8Bytes: Int = 140) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallbackBaseName }

        var buffer = String()
        buffer.reserveCapacity(trimmed.count)

        for scalar in trimmed.unicodeScalars {
            let value = scalar.value
            if value == 0 {
                continue
            }
            if value == 0x09 || value == 0x0A || value == 0x0D {
                buffer.append(" ")
                continue
            }
            if value <= 0x1F || value == 0x7F || CharacterSet.controlCharacters.contains(scalar) {
                continue
            }
            if forbiddenFilenameScalars.contains(scalar) {
                buffer.append(" ")
                continue
            }
            buffer.unicodeScalars.append(scalar)
        }

        // 折叠连续空白，并去除前导 `.` 避免隐藏文件或 `.` / `..`
        let collapsed = collapseWhitespace(in: buffer)
        let strippedLeadingDots = stripLeadingDotsAndSpaces(from: collapsed)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !strippedLeadingDots.isEmpty,
              strippedLeadingDots != ".",
              strippedLeadingDots != ".." else {
            return fallbackBaseName
        }

        let truncated = truncateToUTF8Bytes(strippedLeadingDots, maxBytes: maxUTF8Bytes)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !truncated.isEmpty,
              truncated != ".",
              truncated != ".." else {
            return fallbackBaseName
        }

        return truncated
    }

    static func strippingStableIDSuffix(from name: String) -> String {
        var current = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while !current.isEmpty {
            let withoutCollision = strippingSingleTrailingCollisionTag(from: current) ?? current
            guard withoutCollision.hasSuffix("]"),
                  let openBracket = withoutCollision.lastIndex(of: "["),
                  openBracket > withoutCollision.startIndex else {
                break
            }
            let beforeBracket = withoutCollision[..<openBracket]
            guard let lastChar = beforeBracket.last, lastChar.isWhitespace else {
                break
            }
            let tagStart = withoutCollision.index(after: openBracket)
            let tagEnd = withoutCollision.index(before: withoutCollision.endIndex)
            guard tagStart < tagEnd else { break }
            let tag = withoutCollision[tagStart..<tagEnd]
            guard !tag.contains("[") && !tag.contains("]") else { break }

            let next = beforeBracket.trimmingCharacters(in: .whitespacesAndNewlines)
            if next == current { break }
            current = next
        }
        return current
    }

    static func stableIDSuffix(forItemID itemID: String) -> String {
        if itemID.hasPrefix("workshop_") {
            let slug = String(itemID.dropFirst("workshop_".count))
            if isPureASCIIDigits(slug) {
                return slug
            }
            let safeSlug = sanitizeIdentifierToken(slug)
            if !safeSlug.isEmpty {
                let candidate = "workshop_\(safeSlug)"
                if candidate.utf8.count <= 48 {
                    return candidate
                }
            }
            return "workshop_\(sha256HexPrefix(itemID, length: 12))"
        }

        if itemID.hasPrefix("local_import_") {
            return "local-\(sha256HexPrefix(itemID, length: 8))"
        }

        let safeToken = sanitizeIdentifierToken(itemID)
        if !safeToken.isEmpty && safeToken.utf8.count <= 48 {
            return safeToken
        }
        return "id-\(sha256HexPrefix(itemID, length: 8))"
    }

    static func formattedLocalName(
        title: String,
        itemID: String,
        fileExtension: String?,
        isDirectory: Bool,
        collisionIndex: Int? = nil
    ) -> String {
        let suffix = stableIDSuffix(forItemID: itemID)
        let stripped = strippingMatchingSuffix(suffix, from: title)

        let extPart: String
        if isDirectory {
            extPart = ""
        } else if let rawExt = fileExtension?.trimmingCharacters(in: .whitespacesAndNewlines) {
            let cleanedExt = String(rawExt.drop(while: { $0 == "." }))
                .filter { char in
                    guard let scalar = char.unicodeScalars.first, char.unicodeScalars.count == 1 else {
                        return true
                    }
                    return !forbiddenFilenameScalars.contains(scalar)
                        && scalar.value > 0x1F
                        && scalar.value != 0x7F
                }
            extPart = cleanedExt.isEmpty ? "" : ".\(cleanedExt)"
        } else {
            extPart = ""
        }

        let collisionTag = collisionIndex.map { " (\($0))" } ?? ""
        let tail = " [\(suffix)]\(collisionTag)\(extPart)"
        let maxBaseBytes = max(16, 200 - tail.utf8.count)
        let base = sanitizedBaseName(from: stripped, maxUTF8Bytes: maxBaseBytes)
        return "\(base)\(tail)"
    }

    static func extractWorkshopSlug(fromFolderName folderName: String) -> String? {
        if folderName.hasPrefix("workshop_") {
            let remainder = String(folderName.dropFirst("workshop_".count))
            return remainder.isEmpty ? nil : remainder
        }

        if let tag = extractTrailingBracketTag(from: folderName) {
            if tag.hasPrefix("workshop_") {
                let remainder = String(tag.dropFirst("workshop_".count))
                return remainder.isEmpty ? nil : remainder
            }
            if isPureASCIIDigits(tag) {
                return tag
            }
        }

        return nil
    }

    static func extractNumericWorkshopID(fromFolderName folderName: String) -> String? {
        if isPureASCIIDigits(folderName) {
            return folderName
        }
        if let slug = extractWorkshopSlug(fromFolderName: folderName),
           isPureASCIIDigits(slug) {
            return slug
        }
        return nil
    }

    static func folderName(_ folderName: String, matchesItemID itemID: String) -> Bool {
        guard !folderName.isEmpty, !itemID.isEmpty else { return false }

        if folderName.caseInsensitiveCompare(itemID) == .orderedSame {
            return true
        }

        let expectedSuffix = stableIDSuffix(forItemID: itemID)
        if let tag = extractTrailingBracketTag(from: folderName),
           tag.caseInsensitiveCompare(expectedSuffix) == .orderedSame {
            return true
        }

        if itemID.hasPrefix("workshop_") {
            let expectedSlug = String(itemID.dropFirst("workshop_".count))
            if !expectedSlug.isEmpty,
               let extractedSlug = extractWorkshopSlug(fromFolderName: folderName),
               extractedSlug.caseInsensitiveCompare(expectedSlug) == .orderedSame {
                return true
            }
        }

        return false
    }

    static func folderName(_ folderName: String, matchesWorkshopID workshopID: String) -> Bool {
        let cleanID = cleanedWorkshopID(from: workshopID)
        guard !folderName.isEmpty, !cleanID.isEmpty else { return false }

        if folderName == "workshop_\(cleanID)" || folderName == cleanID {
            return true
        }
        if extractWorkshopSlug(fromFolderName: folderName) == cleanID {
            return true
        }
        if extractNumericWorkshopID(fromFolderName: folderName) == cleanID {
            return true
        }
        if Self.folderName(folderName, matchesItemID: "workshop_\(cleanID)") {
            return true
        }
        return false
    }

    static func looksLikeWorkshopFolderName(_ folderName: String) -> Bool {
        extractWorkshopSlug(fromFolderName: folderName) != nil
    }

    static func findWorkshopFolder(
        in mediaFolder: URL,
        matchingWorkshopID workshopID: String,
        fallbackScanProjectJSON: Bool = true
    ) -> URL? {
        let cleanID = cleanedWorkshopID(from: workshopID)
        guard !cleanID.isEmpty else { return nil }

        let fileManager = FileManager.default
        let directCandidates = [
            mediaFolder.appendingPathComponent("workshop_\(cleanID)", isDirectory: true),
            mediaFolder.appendingPathComponent(cleanID, isDirectory: true)
        ]
        for candidate in directCandidates {
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                return candidate
            }
        }

        let childURLs = (try? fileManager.contentsOfDirectory(
            at: mediaFolder,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        let childDirectories = childURLs
            .filter { url in
                (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        if let matched = childDirectories.first(where: { folderName($0.lastPathComponent, matchesWorkshopID: cleanID) }) {
            return matched
        }

        guard fallbackScanProjectJSON else { return nil }

        for directory in childDirectories {
            let directProject = directory.appendingPathComponent("project.json")
            if projectJSON(directProject, matchesWorkshopID: cleanID) {
                return directory
            }
            let nestedProject = directory
                .appendingPathComponent("steamapps/workshop/content/431960/\(cleanID)/project.json")
            if projectJSON(nestedProject, matchesWorkshopID: cleanID) {
                return directory
            }
        }

        return nil
    }

    static func replacingPathPrefix(_ path: String, from oldRoot: String, to newRoot: String) -> String? {
        let standardizedPath = normalizeStandardizedPath(path)
        let standardizedOld = normalizeStandardizedPath(oldRoot)
        let standardizedNew = normalizeStandardizedPath(newRoot)

        guard !standardizedPath.isEmpty, !standardizedOld.isEmpty, !standardizedNew.isEmpty else {
            return nil
        }

        if standardizedPath == standardizedOld {
            return standardizedNew
        }

        let prefix = standardizedOld == "/" ? "/" : standardizedOld + "/"
        guard standardizedPath.hasPrefix(prefix) else { return nil }

        if standardizedOld == "/" {
            return standardizedNew == "/" ? standardizedPath : standardizedNew + standardizedPath
        }
        let remainder = String(standardizedPath.dropFirst(standardizedOld.count))
        return standardizedNew == "/" ? remainder : standardizedNew + remainder
    }

    static func replacingFileURLPrefix(_ urlString: String, from oldRoot: String, to newRoot: String) -> String? {
        if let url = URL(string: urlString), url.isFileURL {
            guard let updatedPath = replacingPathPrefix(url.path, from: oldRoot, to: newRoot) else {
                return nil
            }
            return URL(fileURLWithPath: updatedPath).absoluteString
        }

        if urlString.hasPrefix("/") {
            return replacingPathPrefix(urlString, from: oldRoot, to: newRoot)
        }

        return nil
    }

    // MARK: - Private Helpers

    private static func cleanedWorkshopID(from workshopID: String) -> String {
        if workshopID.hasPrefix("workshop_") {
            return String(workshopID.dropFirst("workshop_".count))
        }
        return workshopID
    }

    private static func isPureASCIIDigits(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return value.unicodeScalars.allSatisfy { $0.value >= 0x30 && $0.value <= 0x39 }
    }

    private static func sanitizeIdentifierToken(_ value: String) -> String {
        var result = String()
        result.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            let v = scalar.value
            let isUpper = v >= 0x41 && v <= 0x5A
            let isLower = v >= 0x61 && v <= 0x7A
            let isDigit = v >= 0x30 && v <= 0x39
            let isAllowedPunct = v == 0x5F || v == 0x2D // '_' or '-'
            if isUpper || isLower || isDigit || isAllowedPunct {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private static func sha256HexPrefix(_ input: String, length: Int) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        var hex = String()
        hex.reserveCapacity(length)
        for byte in digest {
            if hex.count >= length { break }
            hex.append(String(format: "%02x", byte))
        }
        return String(hex.prefix(length))
    }

    private static func collapseWhitespace(in value: String) -> String {
        var result = String()
        result.reserveCapacity(value.count)
        var previousWasSpace = false
        for char in value {
            if char.isWhitespace {
                if !previousWasSpace {
                    result.append(" ")
                    previousWasSpace = true
                }
            } else {
                result.append(char)
                previousWasSpace = false
            }
        }
        return result
    }

    private static func stripLeadingDotsAndSpaces(from value: String) -> String {
        var idx = value.startIndex
        while idx < value.endIndex {
            let ch = value[idx]
            if ch == "." || ch.isWhitespace {
                idx = value.index(after: idx)
            } else {
                break
            }
        }
        return String(value[idx...])
    }

    private static func truncateToUTF8Bytes(_ value: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if value.utf8.count <= maxBytes {
            return value
        }
        var result = String()
        var currentBytes = 0
        for char in value {
            let charBytes = char.utf8.count
            if currentBytes + charBytes > maxBytes {
                break
            }
            result.append(char)
            currentBytes += charBytes
        }
        return result
    }

    private static func strippingSingleTrailingCollisionTag(from value: String) -> String? {
        guard value.hasSuffix(")") else { return nil }
        guard let openParen = value.lastIndex(of: "(") else { return nil }
        let digitsStart = value.index(after: openParen)
        let digitsEnd = value.index(before: value.endIndex)
        guard digitsStart < digitsEnd else { return nil }
        let digits = value[digitsStart..<digitsEnd]
        guard digits.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }) else {
            return nil
        }
        guard openParen > value.startIndex else { return nil }
        let beforeParen = value[..<openParen]
        guard let lastChar = beforeParen.last, lastChar.isWhitespace else { return nil }
        let trimmed = beforeParen.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func extractTrailingBracketTag(from value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = strippingSingleTrailingCollisionTag(from: trimmed) ?? trimmed
        guard candidate.hasSuffix("]") else { return nil }
        guard let openBracket = candidate.lastIndex(of: "[") else { return nil }
        guard openBracket > candidate.startIndex else { return nil }
        let beforeBracket = candidate[..<openBracket]
        guard let lastChar = beforeBracket.last, lastChar.isWhitespace else { return nil }
        let tagStart = candidate.index(after: openBracket)
        let tagEnd = candidate.index(before: candidate.endIndex)
        guard tagStart < tagEnd else { return nil }
        let tag = String(candidate[tagStart..<tagEnd])
        guard !tag.contains("[") && !tag.contains("]") else { return nil }
        return tag
    }

    private static func strippingMatchingSuffix(_ suffix: String, from title: String) -> String {
        var current = title.trimmingCharacters(in: .whitespacesAndNewlines)
        while !current.isEmpty {
            let withoutCollision = strippingSingleTrailingCollisionTag(from: current) ?? current
            guard withoutCollision.hasSuffix("]"),
                  let openBracket = withoutCollision.lastIndex(of: "[") else {
                break
            }
            let tagStart = withoutCollision.index(after: openBracket)
            let tagEnd = withoutCollision.index(before: withoutCollision.endIndex)
            guard tagStart < tagEnd else { break }
            let tag = String(withoutCollision[tagStart..<tagEnd])
            guard tag.caseInsensitiveCompare(suffix) == .orderedSame else { break }

            if openBracket == withoutCollision.startIndex {
                current = ""
                break
            }
            let beforeBracket = withoutCollision[..<openBracket]
            guard let lastChar = beforeBracket.last, lastChar.isWhitespace else {
                break
            }
            current = beforeBracket.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return current
    }

    private static func normalizeStandardizedPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var standardized = (trimmed as NSString).standardizingPath
        while standardized.count > 1 && standardized.hasSuffix("/") {
            standardized.removeLast()
        }
        return standardized
    }

    private static func projectJSON(_ fileURL: URL, matchesWorkshopID cleanID: String) -> Bool {
        guard let data = try? Data(contentsOf: fileURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }

        if let rawID = json["workshopid"] {
            if let str = rawID as? String,
               str.trimmingCharacters(in: .whitespacesAndNewlines) == cleanID {
                return true
            }
            if let num = rawID as? NSNumber, num.stringValue == cleanID {
                return true
            }
        }

        if let rawURL = json["workshopurl"] as? String,
           workshopURL(rawURL, matchesWorkshopID: cleanID) {
            return true
        }

        return false
    }

    private static func workshopURL(_ rawURL: String, matchesWorkshopID cleanID: String) -> Bool {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        if let components = URLComponents(string: trimmed) {
            if let idValue = components.queryItems?.first(where: { $0.name.caseInsensitiveCompare("id") == .orderedSame })?.value,
               idValue == cleanID {
                return true
            }
            let pathTokens = components.path.split(separator: "/").map(String.init)
            if pathTokens.last == cleanID {
                return true
            }
        }

        let fallbackTokens = trimmed.split(whereSeparator: { $0 == "/" || $0 == "?" || $0 == "&" || $0 == "=" })
        return fallbackTokens.contains(where: { String($0) == cleanID })
    }
}
