// SPDX-License-Identifier: MIT
import Foundation
import OSLog

/// Extracts the lexicographically first image file directly under the given folder URL.
/// Subdirectories are NOT walked.
public struct FolderCoverExtractor: CoverImageExtractor {
    // Phase 2.6b-2 T-C fixup: BookCategory.supportedExtensions に含まれる全画像拡張子に揃える。
    // heic/heif/tiff/tif/webp/avif は macOS NSImage で描画可能。
    /// フォルダ本のページとして数える画像の拡張子（小文字）。
    package static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "bmp",
        "heic", "heif", "tiff", "tif", "avif"
    ]

    private static let logger = Logger(subsystem: "app.shelfsmith.stacknest", category: "FolderCoverExtractor")

    public init() {}

    public func extractCoverImage(from url: URL) async throws -> Data {
        return try await extractCoverImage(from: url, preferredName: nil)
    }

    public func extractCoverImage(from url: URL, preferredName: String?) async throws -> Data {
        return try await Task.detached(priority: .userInitiated) {
            try Self.extract(from: url, preferredName: preferredName)
        }.value
    }

    /// フォルダは順次読みではないので打ち切りは起こらない（常に truncated: false）。
    public func listImageEntries(in url: URL) async throws -> ArchiveListing {
        return try await Task.detached(priority: .userInitiated) {
            ArchiveListing(names: try Self.listImageFiles(at: url)
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }, truncated: false)
        }.value
    }

    /// フォルダは順次読みではないので打ち切りは起こらない（常に truncated: false）。
    public func countImageEntries(in url: URL) async throws -> ArchiveEntryCount {
        return try await Task.detached(priority: .userInitiated) {
            ArchiveEntryCount(count: try Self.count(from: url), truncated: false)
        }.value
    }

    /// Phase 2.5i: フォルダ内の最初の PDF ファイル (natural sort 順) を Data として返す。
    /// PDF が無ければ nil。サブディレクトリは辿らない。
    /// 読み出し失敗時は OSLog warning を残して nil を返す (caller は「PDF なし」と区別できない)。
    public func extractFirstPDFData(in url: URL) async throws -> Data? {
        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else {
                return nil
            }
            let pdf = entries
                .filter { $0.pathExtension.lowercased() == "pdf" }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                .first
            guard let pdf else { return nil }
            do {
                return try Data(contentsOf: pdf)
            } catch {
                Self.logger.warning("extractFirstPDFData: read failed for \(pdf.path, privacy: .public): \(String(describing: error), privacy: .public)")
                return nil
            }
        }.value
    }

    private static func count(from url: URL) throws -> Int {
        try listImageFiles(at: url).count
    }

    /// `url` を実体に解いた場所（`realpath(3)`）。解けなければ nil。
    package static func resolvedLocation(_ url: URL) -> URL? {
        guard let pointer = realpath(url.path, nil) else { return nil }
        defer { free(pointer) }
        return URL(fileURLWithPath: String(cString: pointer))
    }

    /// 項目 `entry` を実体に解いた場所が、解いたフォルダ `folderResolved` の真に下にあり、通常のファイルなら true。
    /// 解けない項目（壊れたリンクなど）は false。比べるのはパスの構成要素。
    static func isContained(_ entry: URL, in folderResolved: URL) -> Bool {
        containedTarget(entry, in: folderResolved) != nil
    }

    /// `isContained` の本体。通るときは解いた実体を返す。
    private static func containedTarget(_ entry: URL, in folderResolved: URL) -> URL? {
        guard let target = resolvedLocation(entry) else { return nil }
        let folderComponents = folderResolved.standardizedFileURL.pathComponents
        let targetComponents = target.standardizedFileURL.pathComponents
        guard targetComponents.count > folderComponents.count,
              Array(targetComponents.prefix(folderComponents.count)) == folderComponents,
              (try? target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return target
    }

    /// フォルダ本の項目 `name` を読む。読む直前に、項目がフォルダの中の通常のファイルを指していることを確かめ直し、
    /// 解いた実体をリンクを辿らずに開く。確かめに通らなければ `archiveUnreadable` を投げる。
    package static func readEntry(named name: String, in folder: URL) throws -> Data {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != "..",
              let folderResolved = resolvedLocation(folder),
              let target = containedTarget(folder.appendingPathComponent(name), in: folderResolved) else {
            throw ArchiveAdapterError.archiveUnreadable(folder, reason: "entry is not inside the folder")
        }
        let fd = open(target.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw ArchiveAdapterError.archiveUnreadable(folder, reason: "entry could not be opened")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw ArchiveAdapterError.archiveUnreadable(folder, reason: "entry is not a regular file")
        }
        return try handle.readToEnd() ?? Data()
    }

    private static func listImageFiles(at url: URL) throws -> [String] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue,
              let folderResolved = resolvedLocation(url) else {
            throw ArchiveAdapterError.archiveUnreadable(url, reason: "not a directory")
        }
        let names = try fm.contentsOfDirectory(atPath: url.path)
        var skipped = 0
        let kept = names.filter { name in
            let ext = (name as NSString).pathExtension.lowercased()
            guard imageExtensions.contains(ext) else { return false }
            // Keep only regular files whose resolved location is inside the resolved folder
            // (this also excludes subdirectories and links to them).
            let entry = url.appendingPathComponent(name)
            if isContained(entry, in: folderResolved) { return true }
            if (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                skipped += 1
            }
            return false
        }
        if skipped > 0 {
            logger.info("listImageFiles: skipped \(skipped, privacy: .public) linked entries outside \(url.path, privacy: .private)")
        }
        return kept
    }

    private static func extract(from url: URL, preferredName: String?) throws -> Data {
        let names = try listImageFiles(at: url)
        let sorted = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        guard !sorted.isEmpty else { throw ArchiveAdapterError.noImageEntry(url) }
        let target: String
        if let pref = preferredName, sorted.contains(pref) {
            target = pref
        } else {
            target = sorted[0]
        }
        let data = try readEntry(named: target, in: url)
        if !data.isEmpty { return data }
        throw ArchiveAdapterError.noImageEntry(url)
    }
}
