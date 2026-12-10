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
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path),
                  let folder = ResolvedFolder(url) else {
                return nil
            }
            let pdf = names
                .filter { ($0 as NSString).pathExtension.lowercased() == "pdf" }
                .filter { folder.contains(name: $0, extensions: Self.pdfExtensions) }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                .first
            guard let pdf else { return nil }
            do {
                return try Self.readEntry(named: pdf, in: url, extensions: Self.pdfExtensions)
            } catch {
                Self.logger.warning("extractFirstPDFData: read failed for \(url.appendingPathComponent(pdf).path, privacy: .public): \(String(describing: error), privacy: .public)")
                return nil
            }
        }.value
    }

    private static func count(from url: URL) throws -> Int {
        try listImageFiles(at: url).count
    }

    private static let pdfExtensions: Set<String> = ["pdf"]

    /// `url` を実体に解いた場所（`realpath(3)`）。解けなければ nil。
    package static func resolvedLocation(_ url: URL) -> URL? {
        realPath(url.path).map { URL(fileURLWithPath: $0) }
    }

    private static func realPath(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    private static func components(_ path: String) -> [Substring] {
        path.split(separator: "/", omittingEmptySubsequences: true)
    }

    /// 実体に解いたフォルダ本のディレクトリ。1 回の一覧・読み出しの中で使い回す。
    private struct ResolvedFolder {
        let original: URL
        let components: [Substring]

        init?(_ url: URL) {
            guard let real = FolderCoverExtractor.realPath(url.path) else { return nil }
            original = url
            components = FolderCoverExtractor.components(real)
        }

        /// 直下の項目 `name` が、このフォルダの中の通常のファイルで、拡張子が `extensions` にあれば、その実体のパス。
        /// 直下の通常のファイル（リンクでない）はそれ自体が中にある。リンクは実体に解き、解いた先の名前の拡張子も見る。
        func containedTarget(name: String, extensions: Set<String>) -> String? {
            guard !name.isEmpty, !name.contains("/"), name != ".", name != "..",
                  extensions.contains((name as NSString).pathExtension.lowercased()) else { return nil }
            let path = original.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                // A plain (non-link) file listed directly in the folder is inside it by construction.
                return "/" + (components + [Substring(name)]).joined(separator: "/")
            case S_IFLNK:
                guard let target = FolderCoverExtractor.realPath(path) else { return nil }
                let targetComponents = FolderCoverExtractor.components(target)
                guard targetComponents.count > components.count,
                      targetComponents.starts(with: components),
                      extensions.contains((target as NSString).pathExtension.lowercased()) else { return nil }
                var targetInfo = stat()
                guard stat(target, &targetInfo) == 0, (targetInfo.st_mode & S_IFMT) == S_IFREG else { return nil }
                return target
            default:
                return nil
            }
        }

        func contains(name: String, extensions: Set<String>) -> Bool {
            containedTarget(name: name, extensions: extensions) != nil
        }
    }

    /// 項目 `entry` を実体に解いた場所が、解いたフォルダ `folderResolved` の真に下にある画像の通常のファイルなら true。
    /// リンクは解いた先の名前も画像の拡張子であること。解けない項目（壊れたリンクなど）は false。比べるのはパスの構成要素。
    static func isContained(_ entry: URL, in folderResolved: URL) -> Bool {
        guard let folder = ResolvedFolder(folderResolved),
              let parent = realPath(entry.deletingLastPathComponent().path),
              components(parent) == folder.components else { return false }
        return folder.contains(name: entry.lastPathComponent, extensions: imageExtensions)
    }

    /// フォルダ本の項目 `name` を読む。読む直前に、項目がフォルダの中の通常のファイルを指していることを確かめ直し、
    /// 解いた実体をリンクを辿らずに開く。確かめに通らなければ `archiveUnreadable` を投げる。
    package static func readEntry(named name: String, in folder: URL) throws -> Data {
        try readEntry(named: name, in: folder, extensions: imageExtensions)
    }

    private static func readEntry(named name: String, in folder: URL, extensions: Set<String>) throws -> Data {
        guard let resolved = ResolvedFolder(folder),
              let target = resolved.containedTarget(name: name, extensions: extensions) else {
            throw ArchiveAdapterError.archiveUnreadable(folder, reason: "entry is not inside the folder")
        }
        let fd = open(target, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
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
              let folder = ResolvedFolder(url) else {
            throw ArchiveAdapterError.archiveUnreadable(url, reason: "not a directory")
        }
        let names = try fm.contentsOfDirectory(atPath: url.path)
        var skipped = 0
        let kept = names.filter { name in
            guard imageExtensions.contains((name as NSString).pathExtension.lowercased()) else { return false }
            // Keep only regular files inside the resolved folder (this also excludes subdirectories).
            if folder.contains(name: name, extensions: imageExtensions) { return true }
            var info = stat()
            if lstat(url.appendingPathComponent(name).path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK {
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
        // readEntry re-checks the entry, so a preferred name can be read without listing the folder.
        if let pref = preferredName, let data = try? readEntry(named: pref, in: url), !data.isEmpty {
            return data
        }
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
