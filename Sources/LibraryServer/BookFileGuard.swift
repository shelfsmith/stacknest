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

    /// 絶対パスを実在の綴りに解いた URL。絶対パスでなければ nil。同じ結果を渡し直しても変わらない。
    /// 実在する最も深い祖先を `realpath` で解き（リンクを `..` より先にたどる）、残りの実在しない構成要素を
    /// 字面で足す。残りに `..` があると、それを畳んだ後の構成要素が実在することがあるので、畳んだ結果を
    /// もう一度解く（2 回目の入力には `..` が無いので、そこで止まる）。
    /// Foundation の `resolvingSymlinksInPath()` は実在するパスの `/private` を外し、実在しないパスでは途中の
    /// リンクをたどらないため、実在の有無で綴りが揃わない。それを避けるためにこの作りにしている。
    static func resolved(_ path: String) -> URL? {
        guard path.hasPrefix("/") else { return nil }
        let first = resolveOnce(path)
        // A collapsed ".." may expose existing components (and links) in the tail; resolve again.
        guard first.collapsedParent else { return URL(fileURLWithPath: first.path) }
        return URL(fileURLWithPath: resolveOnce(first.path).path)
    }

    /// 1 回分の解決。結果のパスと、残りの部分で `..` を畳んだかを返す。
    private static func resolveOnce(_ path: String) -> (path: String, collapsedParent: Bool) {
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        // Walk up from the full path to the deepest prefix that the file system can resolve; the root is the floor.
        var count = components.count
        var real = "/"
        while count > 0 {
            if let resolvedPrefix = realPath("/" + components.prefix(count).joined(separator: "/")) {
                real = resolvedPrefix
                break
            }
            count -= 1
        }
        var parts = real.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var collapsedParent = false
        // The remaining components do not exist; normalize them lexically.
        for component in components.dropFirst(count) {
            switch component {
            case ".": continue
            case "..":
                collapsedParent = true
                if !parts.isEmpty { parts.removeLast() }
            default: parts.append(component)
            }
        }
        return ("/" + parts.joined(separator: "/"), collapsedParent)
    }

    /// 比較用に畳んだ構成要素（NFC＋小文字）。
    static func folded(_ component: String) -> String {
        component.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// `url`（`resolved(_:)` で解いたもの）がライブラリのパッケージの中（パッケージそのものを含む）なら true。
    /// 構成要素のどれかの拡張子が畳んで `stacknest` のとき、または `servedBundles` のどれか（同じく解いて畳む）が
    /// 構成要素の単位で前に一致するとき。
    static func isInsideLibraryPackage(_ url: URL, servedBundles: [URL]) -> Bool {
        let target = foldedComponents(url)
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

    /// `folder`（`resolved(_:)` で解いたもの）がフォルダ本なら true（ディレクトリで、直下に画像の通常のファイルが 1 つ以上）。
    /// 画像の拡張子は `FolderCoverExtractor.imageExtensions` と同じ。直下のリンクは、解いた先がこのフォルダの中の
    /// 画像の通常のファイルなら数える（フォルダの外を指すリンクは数えない）。
    static func isFolderBook(_ folder: URL) -> Bool {
        let values = try? folder.resourceValues(forKeys: [.isDirectoryKey])
        guard values?.isDirectory == true,
              let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { return false }
        let folderComponents = foldedComponents(folder)
        return entries.contains { entry in
            guard isImageName(entry) else { return false }
            if isRegularFile(entry) { return true }
            // A link entry counts only when its target is an image file inside this folder.
            guard let target = resolved(entry.path), isImageName(target), isRegularFile(target) else { return false }
            let targetComponents = foldedComponents(target)
            return targetComponents.count > folderComponents.count
                && Array(targetComponents.prefix(folderComponents.count)) == folderComponents
        }
    }

    /// 再リンクの差し替え先として受け付けるなら true。`roots` が nil なら（127.0.0.1 の口）ルートを見ない。
    /// 順に: 絶対パスで `.`・`..` の構成要素が無い → 実体に解く → ライブラリのパッケージの中なら断る → 実在する → 本として読めるファイルか
    /// フォルダ本 → `roots` があれば、解いたどれかのルートより真に下（構成要素が多く、前が一致する）。
    static func relinkTargetIsAcceptable(newPath: String, roots: [String]?, servedBundles: [URL],
                                         userExtensions: UserExtensionMap) async -> Bool {
        guard !hasDotComponents(newPath), let target = resolved(newPath) else { return false }
        if isInsideLibraryPackage(target, servedBundles: servedBundles) { return false }
        guard itemExists(target) else { return false }
        guard await isBookKind(target, userExtensions: userExtensions) else { return false }
        if let roots { return isStrictlyBelowAnyRoot(target, roots: roots) }
        return true
    }

    /// サーバの記録が無い復元で、送られたパスを行に残してよいなら true。`roots` が nil なら（127.0.0.1 の口）ルートを見ない。
    /// 絶対パスで `.`・`..` の構成要素が無く、ライブラリのパッケージの中でなく、`roots` があれば解いたどれかのルートより真に下であること。
    /// 実在しなくてよい（行だけ戻す運用がある）。実在するなら、本として読めるファイルかフォルダ本であること。
    static func restorePathIsAcceptable(path: String, roots: [String]?, servedBundles: [URL],
                                        userExtensions: UserExtensionMap) async -> Bool {
        guard !hasDotComponents(path), let target = resolved(path) else { return false }
        if isInsideLibraryPackage(target, servedBundles: servedBundles) { return false }
        if let roots, !isStrictlyBelowAnyRoot(target, roots: roots) { return false }
        if itemExists(target) { return await isBookKind(target, userExtensions: userExtensions) }
        return true
    }

    /// OS が `path` 全体を実体に解けたとき（`realpath` が成功したとき）だけ、その実体の URL。解けなければ nil。
    /// `resolved` と違い、実在しない部分を字面で補わない（先の無いリンクや、その後ろの `..` を畳まない）。
    static func existingResolvedEntry(_ path: String) -> URL? {
        guard path.hasPrefix("/"), let real = realPath(path) else { return nil }
        return URL(fileURLWithPath: real)
    }

    /// 構成要素に `.` か `..` を含むなら true（解く前の綴りで見る）。
    static func hasDotComponents(_ path: String) -> Bool {
        path.split(separator: "/", omittingEmptySubsequences: true).contains { $0 == "." || $0 == ".." }
    }

    /// `target`（解いたもの）が、解いたどれかのルートより構成要素が多く、前が一致するなら true。
    /// 許す側の比較なので、構成要素は畳まずにそのまま比べる。
    private static func isStrictlyBelowAnyRoot(_ target: URL, roots: [String]) -> Bool {
        let components = pathComponents(target)
        for root in roots {
            guard let resolvedRoot = resolved(root) else { continue }
            let prefix = pathComponents(resolvedRoot)
            if components.count > prefix.count, Array(components.prefix(prefix.count)) == prefix {
                return true
            }
        }
        return false
    }

    /// 本として読める通常のファイルか、フォルダ本なら true。
    private static func isBookKind(_ target: URL, userExtensions: UserExtensionMap) async -> Bool {
        if await isReadableBook(target, userExtensions: userExtensions) { return true }
        return isFolderBook(target)
    }

    /// その場所に何か（たどれないリンクを含む）があれば true。
    private static func itemExists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    private static func pathComponents(_ url: URL) -> [String] {
        url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    private static func isImageName(_ url: URL) -> Bool {
        FolderCoverExtractor.imageExtensions.contains(url.pathExtension.lowercased())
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
