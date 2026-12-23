// SPDX-License-Identifier: MIT
import Foundation
import AppCore
import ArchiveAdapter
import LibraryStore

/// 保存された本のパスを分類する部品（純粋な static 関数だけ）。
/// - `resolved`: パスを実在の綴りに解く（リンクをたどり、`/tmp` → `/private/tmp` などを揃える）。
/// - `isInsideLibraryPackage`: ライブラリのパッケージ（`.stacknest`・配信中のライブラリ）の中か。
/// - `isReadableBook` / `isFolderBook`: 本として読めるファイル・フォルダか。
/// - `openableURL` / `downloadableURL` / `trashIsAcceptable`: 保存された本のパスを開く・返す・ゴミ箱へ移す前の確かめ。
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
        await relinkTargetIsAcceptable(newPath: newPath, rootsProvider: { roots },
                                       servedBundles: servedBundles, userExtensions: userExtensions)
    }

    /// `relinkTargetIsAcceptable(newPath:roots:servedBundles:userExtensions:)` と同じ判定。ルートは
    /// ほかの確かめをすべて通った後で一度だけ `rootsProvider` から得る（nil なら見ない）。
    static func relinkTargetIsAcceptable(newPath: String, rootsProvider: () -> [String]?, servedBundles: [URL],
                                         userExtensions: UserExtensionMap) async -> Bool {
        guard !hasDotComponents(newPath), let target = resolved(newPath) else { return false }
        if isInsideLibraryPackage(target, servedBundles: servedBundles) { return false }
        guard itemExists(target) else { return false }
        guard await isBookKind(target, userExtensions: userExtensions) else { return false }
        if let roots = rootsProvider() { return isStrictlyBelowAnyRoot(target, roots: roots) }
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

    /// 行の保存されたパスを開く・動かす前の確かめ。開いてよければ、開く対象の URL を返す。
    /// パスが無い・ライブラリのパッケージの中なら nil。それ以外は、OS が全体を解ければその実体、
    /// 解けなければ（ファイルが無い）`resolved` の綴り（開けば今どおり「見つからない」になる）。
    static func openableURL(for row: BookRow, servedBundles: [URL]) -> URL? {
        openableURL(forPath: row.path, servedBundles: servedBundles)
    }

    /// `openableURL(for:servedBundles:)` のパス版（保守の走査など、パスだけを持つ呼び出し側のため）。
    static func openableURL(forPath path: String?, servedBundles: [URL]) -> URL? {
        guard let path, !path.isEmpty,
              let target = existingResolvedEntry(path) ?? resolved(path) else { return nil }
        if isInsideLibraryPackage(target, servedBundles: servedBundles) { return nil }
        return target
    }

    /// 開く前の確かめで断ったことを表すエラー（ハンドラは 404 にする）。原本が無いときの
    /// `BookContentError.invalidPath` とは区別する。
    struct Refused: Error, Sendable {}

    /// ゴミ箱へ移す対象の場所: 保存されたパスの親を実体に解き、最後の構成要素をそのまま足したもの。
    /// 最後の構成要素がリンクならリンクそのもの（リンクの先は動かさない）、そうでなければ実体と同じ。
    /// 絶対パスでない・空・最後の構成要素が `.` か `..` なら nil。
    static func trashTarget(forPath path: String?) -> URL? {
        guard let path, path.hasPrefix("/") else { return nil }
        let last = (path as NSString).lastPathComponent
        guard !last.isEmpty, last != "/", last != ".", last != ".." else { return nil }
        let parent = (path as NSString).deletingLastPathComponent
        guard let resolvedParent = existingResolvedEntry(parent) ?? resolved(parent) else { return nil }
        return resolvedParent.appendingPathComponent(last)
    }

    /// 原本をそのまま返してよければ、その実体の URL。`openableURL` に加えて、通常のファイルで、本として読めること。
    static func downloadableURL(for row: BookRow, servedBundles: [URL],
                                userExtensions: UserExtensionMap) async -> URL? {
        guard let target = openableURL(for: row, servedBundles: servedBundles),
              await isReadableBook(target, userExtensions: userExtensions) else { return nil }
        return target
    }

    /// ゴミ箱へ移してよいなら true。`target` は `trashTarget(forPath:)` が返した場所（動かす対象そのもの）。
    /// 常に、パッケージの中でないこと。その場所が（リンクでない）ディレクトリなら加えて:
    /// ライブラリのパッケージ（`.stacknest`・配信中の書庫）を含まない・監視フォルダ自身でもその祖先でもない・
    /// ほかの本のパスの祖先でもない。どの比較も両辺を解いて、構成要素を畳んで行う。
    static func trashIsAcceptable(_ target: URL, watchedFolders: [String], otherBookPaths: [String],
                                  servedBundles: [URL]) -> Bool {
        if isInsideLibraryPackage(target, servedBundles: servedBundles) { return false }
        // Only a real directory (not a link to one) carries the reverse checks; moving a link leaves its target alone.
        let type = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.type] as? FileAttributeType
        guard type == .typeDirectory else { return true }
        let directory = foldedComponents(target)
        // A watched folder that is this directory or below it.
        for folder in watchedFolders {
            guard let target = existingResolvedEntry(folder) ?? Self.resolved(folder) else { continue }
            if isPrefix(directory, of: foldedComponents(target), strictly: false) { return false }
        }
        // A served library bundle at or below this directory (bundles need not carry the package extension).
        for bundle in servedBundles {
            guard let target = existingResolvedEntry(bundle.path) ?? Self.resolved(bundle.path) else { continue }
            if isPrefix(directory, of: foldedComponents(target), strictly: false) { return false }
        }
        // Another book stored below this directory.
        for path in otherBookPaths {
            guard let target = existingResolvedEntry(path) ?? Self.resolved(path) else { continue }
            if isPrefix(directory, of: foldedComponents(target), strictly: true) { return false }
        }
        return !containsLibraryPackage(target)
    }

    /// `directory` の下のどこかに、拡張子が畳んで `stacknest` の項目があれば true（リンクはたどらない）。
    /// 下のどこかが読めなければ、無いとは言えないので、あるときと同じ true。
    private static func containsLibraryPackage(_ directory: URL) -> Bool {
        var unreadable = false
        guard let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: nil, options: [],
            errorHandler: { _, _ in unreadable = true; return false }) else { return true }
        for case let entry as URL in enumerator
        where folded(entry.lastPathComponent).hasSuffix("." + packageExtension) {
            return true
        }
        return unreadable
    }

    /// `prefix` が `components` の前と一致するなら true。`strictly` なら構成要素が真に多いときだけ。
    private static func isPrefix(_ prefix: [String], of components: [String], strictly: Bool) -> Bool {
        guard components.count >= prefix.count, !(strictly && components.count == prefix.count) else { return false }
        return Array(components.prefix(prefix.count)) == prefix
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
