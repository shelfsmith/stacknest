// SPDX-License-Identifier: MIT
import Foundation
import AppCore
import ArchiveAdapter

/// 保存された本のパスを分類する部品（純粋な static 関数だけ）。
/// - `resolved`: パスを実在の綴りに解く（リンクをたどり、`/tmp` → `/private/tmp` などを揃える）。
/// - `isInsideLibraryPackage`: ライブラリのパッケージ（`.stacknest`・配信中のライブラリ）の中か。
/// - `isReadableBook` / `isFolderBook`: 本として読めるファイル・フォルダか。
enum BookFileGuard {
    /// ライブラリのパッケージの拡張子（畳んだ形）。
    static let packageExtension = "stacknest"

    /// 絶対パスを実在の綴りに解いた URL。絶対パスでなければ nil。
    /// 実在する最も深い祖先を `realpath` で解き（リンクを `..` より先にたどる）、残りの実在しない構成要素を
    /// 字面で足す。Foundation の `resolvingSymlinksInPath()` は実在するパスの `/private` を外し、実在しない
    /// パスでは途中のリンクをたどらないため、実在の有無で綴りが揃わない。それを避けるためにこの作りにしている。
    static func resolved(_ path: String) -> URL? {
        guard path.hasPrefix("/") else { return nil }
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        // Walk up from the full path to the deepest prefix that the file system can resolve.
        for count in stride(from: components.count, through: 0, by: -1) {
            let prefix = "/" + components.prefix(count).joined(separator: "/")
            guard let real = realPath(prefix) else { continue }
            var parts = real.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            // The remaining components do not exist; normalize them lexically.
            for component in components.dropFirst(count) {
                switch component {
                case ".": continue
                case "..": if !parts.isEmpty { parts.removeLast() }
                default: parts.append(component)
                }
            }
            return URL(fileURLWithPath: "/" + parts.joined(separator: "/"))
        }
        return nil
    }

    /// 比較用に畳んだ構成要素（NFC＋小文字）。
    static func folded(_ component: String) -> String {
        component.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// `resolved`（`resolved(_:)` で解いたもの）がライブラリのパッケージの中（パッケージそのものを含む）なら true。
    /// 構成要素のどれかの拡張子が畳んで `stacknest` のとき、または `servedBundles` のどれか（同じく解いて畳む）が
    /// 構成要素の単位で前に一致するとき。
    static func isInsideLibraryPackage(_ resolved: URL, servedBundles: [URL]) -> Bool {
        let target = foldedComponents(resolved)
        if target.contains(where: { ($0 as NSString).pathExtension == packageExtension }) {
            return true
        }
        for bundle in servedBundles {
            guard let resolvedBundle = Self.resolved(bundle.path) else { continue }
            let prefix = foldedComponents(resolvedBundle)
            if !prefix.isEmpty, target.count >= prefix.count, Array(target.prefix(prefix.count)) == prefix {
                return true
            }
        }
        return false
    }

    /// `resolved` が本として読めるファイルなら true。通常のファイルでなければ false。
    /// 拡張子（小文字）が登録できる拡張子（標準＋足したもの）なら true。それ以外は中身を開いて 1 ページ以上あるか。
    static func isReadableBook(_ resolved: URL, userExtensions: UserExtensionMap) async -> Bool {
        guard isRegularFile(resolved) else { return false }
        let ext = resolved.pathExtension.lowercased()
        if !ext.isEmpty, BookCategory.registrableExtensions(userExtensions: userExtensions).contains(ext) {
            return true
        }
        guard let content = try? BookContentFactory.make(path: resolved.path, userExtensions: userExtensions) else {
            return false
        }
        return ((try? await content.pageCount) ?? 0) >= 1
    }

    /// `resolved` がフォルダ本なら true（ディレクトリで、直下に画像の通常のファイルが 1 つ以上）。
    /// 画像の拡張子は `FolderCoverExtractor.imageExtensions` と同じ。
    static func isFolderBook(_ resolved: URL) -> Bool {
        let values = try? resolved.resourceValues(forKeys: [.isDirectoryKey])
        guard values?.isDirectory == true,
              let entries = try? FileManager.default.contentsOfDirectory(
                at: resolved, includingPropertiesForKeys: [.isRegularFileKey])
        else { return false }
        return entries.contains { entry in
            FolderCoverExtractor.imageExtensions.contains(entry.pathExtension.lowercased()) && isRegularFile(entry)
        }
    }

    private static func foldedComponents(_ url: URL) -> [String] {
        url.path.split(separator: "/", omittingEmptySubsequences: true).map { folded(String($0)) }
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private static func realPath(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }
}
