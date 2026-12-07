// SPDX-License-Identifier: MIT
import Foundation
import LibraryStore
import ArchiveAdapter
import StackroomFormat
import EPUBAdapter
import OSLog

/// 取り込み時のエラー。
public enum BookImportError: Error, Equatable {
    /// 指定パスにファイル/フォルダが存在しない（CLI/API から任意パスを渡せるため検証する）。
    case fileNotFound
    /// ディレクトリ候補が importable な画像/PDF を1件も含まない（Codex Finding 3）。
    /// FolderWatcher のサイズ>0 ガードは空フォルダ/コピー中を弾くだけで、「サイズは正だが
    /// 中身に画像が1枚も無い」ディレクトリ（テキストのみ・孫階層のみ・パッケージメタデータのみ）
    /// は素通りする。これを 0-page book として insert すると、dedup が path ベースのため、
    /// 後から本物のページを追加しても二度と再取込されない永久破損 book になる。
    /// アーカイブファイル（zip/rar 等）の 0-page 挙動は変更しない（本 Finding のスコープ外）。
    case folderHasNoImportablePages
    /// G72（B12）: パッケージのディレクトリ（`.app`・StackNest のライブラリ（`.stacknest`）など）は本として取り込まない。
    case isPackage
}

/// headless 取り込みコア。GUI / CLI / サーバ / MCP から再利用できる純粋な Sendable 型。
/// ViewerSettings・AppKit・SwiftUI への依存を持たない。
public struct BookImporter: Sendable {
    private let database: Database
    private let bundleURL: URL
    private let format: FilenameFormat
    /// G64: 足した拡張子の本の表紙の最後の手段（Quick Look）。テストは偽物を渡す。
    private let thumbnailer: any CoverThumbnailing
    private static let logger = Logger(subsystem: "app.shelfsmith.stacknest", category: "BookImporter")

    // fileType integer values matching Stackroom convention (stored in book.file_type)
    private enum FileTypeCode {
        static let zip = 2      // zip / cbz
        static let rar = 3      // cbr / rar
        static let folder = 4   // image folder set
        static let sevenZ = 5   // 7z / cb7
    }

    public struct ImportResult: @unchecked Sendable {
        public var addedIDs: [Int] = []
        public var coverFailures: [URL] = []
        public var alreadyPresent: [URL] = []
        /// Entries where insert or I/O failed. Error is not formally Sendable, hence @unchecked.
        public var failed: [(URL, any Error)] = []
        /// 中断されて全件を処理しきらなかったか（G36）。
        ///
        /// **呼び出し側が「全部処理した」と誤認しないための印。** 既に取り込んだ分は
        /// 巻き戻さないので、`addedIDs` 等は「そこまでの分」として正しい値が入る
        /// （`FullScanReport.cancelled` と同じ規律）。
        public var cancelled: Bool = false

        /// 別のバッチの結果を足し込む（G36）。
        ///
        /// `FolderWatcher` はプリセット単位のバッチごとに `add` を呼び、結果をここへ畳む。
        /// **フィールドごとの手書きコピーだと、新しいフィールドを足したときに写し忘れる**
        /// ―― G36 で `cancelled` を足した際に実際に起きかけた（畳み込みを通らず恒久的に
        /// false のままになる欠陥）。畳み込みを型自身の責務にして、写し忘れる場所を 1 つに保つ。
        public mutating func merge(_ other: ImportResult) {
            addedIDs += other.addedIDs
            coverFailures += other.coverFailures
            alreadyPresent += other.alreadyPresent
            failed += other.failed
            // 一度でも中断されたら立ったまま。後続バッチが下ろしてはならない。
            cancelled = cancelled || other.cancelled
        }
        public init() {}
    }

    public init(database: Database, bundleURL: URL, format: FilenameFormat,
                thumbnailer: any CoverThumbnailing = QuickLookCoverThumbnailer()) {
        self.database = database
        self.bundleURL = bundleURL
        self.format = format
        self.thumbnailer = thumbnailer
    }

    /// Adds the given URLs as books. Returns a summary; UI is responsible for showing it.
    /// - Parameters:
    ///   - urls: ファイル / フォルダ URL のリスト
    ///   - autoClassifyEnabled: 自動分類を有効化するか (ViewerSettings.shared を読まない)
    ///   - thickThreshold: archive の page 数閾値 (autoClassifyEnabled == true 時のみ参照)
    ///   - preferEPUBTitle: G54-S4: EPUB に題名があればそれを優先するか
    ///     (`ImportDefaults.effectivePreferEPUBTitle` の解決結果を渡す。ここでは読まない)。
    ///     `autoClassifyEnabled` と同じく既定値を持たない — 渡し忘れをコンパイルエラーで止めるため
    ///     （既定値があると、新しい取り込み経路を足す人が気づかず省略してもビルドが通ってしまい、
    ///     その経路だけ設定が黙って効かなくなる）。
    ///   - userExtensions: G64: 足した拡張子の一覧。呼び出し側が `UserExtensionStore.shared.snapshot` を **1 回だけ**読んで渡す
    ///     （1 回の取り込みは 1 つの一覧で最後まで通す）。`preferEPUBTitle` と同じ理由で既定値を持たない。
    public func add(urls: [URL], autoClassifyEnabled: Bool, thickThreshold: Int, preferEPUBTitle: Bool,
                    userExtensions: UserExtensionMap) async -> ImportResult {
        var result = ImportResult()
        let existingPaths = (try? Set(database.fetchAllBooks().map { $0.path ?? "" })) ?? []
        let thumbnailsDir = bundleURL.appendingPathComponent("Thumbnails")
        try? FileManager.default.createDirectory(at: thumbnailsDir, withIntermediateDirectories: true)

        // Sequential execution keeps DB writes serial (safe for auto-increment ID retrieval)
        for url in urls {
            // G36: 中断は**本の境界**で見る。1 冊の途中（表紙抽出中など）で抜けると
            // DB 行はあるが表紙が無い中途半端な本ができるため、走り出した 1 冊は最後までやる。
            // 既に取り込んだ分は巻き戻さない ―― ロールバックは表紙ファイルの削除等を伴い、
            // **失敗したロールバックが新しい欠陥になる**。
            if Task.isCancelled {
                result.cancelled = true
                break
            }
            if existingPaths.contains(url.path) {
                result.alreadyPresent.append(url)
                continue
            }
            // 存在しないパスをレコード化しない（CLI/API から任意パスを渡せるため検証）。
            guard FileManager.default.fileExists(atPath: url.path) else {
                result.failed.append((url, BookImportError.fileNotFound))
                continue
            }
            // G72（B12）: パッケージのディレクトリは中に画像があっても本にしない（どの入口から来ても）。
            if PackageDirectory.isPackage(url) {
                result.failed.append((url, BookImportError.isPackage))
                continue
            }
            do {
                // 1. page count を確定 + PDF fallback で cover data を取得 (画像 first hit 優先)。
                var pageCount = 0
                // G26 Import gate fixup: 打ち切り読みから出た pageCount は DB に書かない
                // (TruncatedReadPolicy — viewer 側と同じ規則を import 経路にも適用)。
                // truncated == true のとき countImageEntries は必ず count > 0 を返す
                // (0 件なら count() 内部で throw する) ので、下の PDF fallback 分岐
                // (pageCount == 0 が条件) とは排他的 — フラグを PDF 側で上書きする必要はない。
                var pageCountTruncated = false
                var coverDataOverride: Data? = nil
                // G64: 足した拡張子の本の種類（足していなければ nil＝今までどおりの分岐）。
                let addedCategory = BookCategory.userCategory(path: url.path, userExtensions: userExtensions)
                // G64: 足したアーカイブを StackNest が読めなかった（開けない・画像も PDF も無い）。
                // 本の種類の自動分類にページ数を渡さない（0 ページは事実ではない）。
                var addedArchiveUnreadable = false
                // G54-S4 修正ラウンド1: `ArchiveAdapter.coverExtractor(for:)` は「表紙候補を選ぶ用」
                // （EPUB・将来 PDF も含む）に対して、取り込みはフォルダ・zip 系アーカイブだけを扱う
                // `importExtractor(for:)` を使う。EPUB・PDF は下の専用分岐（EPUBAdapter.reader /
                // PDFBookContent）でページ数・表紙を扱うため、ここで汎用アーカイブとして拾ってしまうと
                // 専用分岐が黙ってスキップされる（G54-S4 Task1 で EPUB 取り込みが実際にこれで壊れた）。
                // G64: 足した拡張子は `BookExtractors` が振る（足したアーカイブは libarchive）。
                let archiveExtractor = BookExtractors.importExtractor(for: url, userExtensions: userExtensions)
                if let addedCategory {
                    // G64: 足した拡張子の本。ページ数は種類ごとに数え、表紙は `extractCoverData` の順
                    // （StackNest が読む → Quick Look）で作る。
                    switch addedCategory {
                    case .archive:
                        if let extractor = archiveExtractor {
                            if let counted = try? await extractor.countImageEntries(in: url) {
                                pageCount = counted.count
                                pageCountTruncated = counted.truncated
                            }
                            if pageCount == 0, let pdf = await ArchivePDFFallback.embeddedPDF(in: url, extractor: extractor) {
                                pageCount = pdf.pageCount
                                // 中の PDF は 1 回だけ取り出す（表紙もここで得る。無ければ下で Quick Look まで進む）。
                                coverDataOverride = pdf.cover
                            }
                        }
                        addedArchiveUnreadable = pageCount == 0
                    case .image:
                        if BookContentFactory.imageIOCanOpen(url) { pageCount = 1 }
                    case .video, .text, .folder:
                        break
                    }
                    if coverDataOverride == nil, let data = try? await CoverRefresher.extractCoverData(
                        sourceURL: url, preferredName: nil, userExtensions: userExtensions, thumbnailer: thumbnailer) {
                        coverDataOverride = CoverImageResizer.resizeJPEG(data, maxPixelSize: 1200)
                    }
                } else if let extractor = archiveExtractor {
                    if let counted = try? await extractor.countImageEntries(in: url) {
                        pageCount = counted.count
                        pageCountTruncated = counted.truncated
                    }
                    // archive 内 PDF fallback（G64 で `ArchivePDFFallback` に出した。振る舞いは同じ）。
                    if pageCount == 0, let pdf = await ArchivePDFFallback.embeddedPDF(in: url, extractor: extractor) {
                        pageCount = pdf.pageCount
                        coverDataOverride = pdf.cover
                    }
                } else if url.pathExtension.lowercased() == "pdf" {
                    // 単独 PDF
                    if let content = PDFBookContent(url: url) {
                        pageCount = content.pageCount
                        coverDataOverride = content.coverJPEG(maxPixelSize: 1200)
                    }
                } else if url.pathExtension.lowercased() == "epub" {
                    // G48 修正ラウンド1: EPUB は契約 EPUBAdapter.reader に表紙を頼む
                    // （Washi は AppCore から見えない）。未登録・表紙なし・失敗はすべて nil →
                    // 既存の coverFailures 経路に落ちる（取り込みは続く）。
                    // 注: 同じループの後段でメタデータ用にもう一度 reader.open(url:) を呼ぶため、
                    // EPUB 1 冊につき Washi を 2 回開くことになる（spike 中央値 63 ms）。
                    // 1 回にまとめる最適化は契約を太らせるので見送る。
                    if let reader = EPUBAdapter.reader {
                        coverDataOverride = await Self.epubCoverData(reader: reader, url: url)
                    }
                } else if VideoFrameExtractor.isSupported(url: url) {
                    // G50: 動画は自動でフレームを 1 枚拾って表紙にする。ページの概念は無いので
                    // pageCount は 0 のまま。取れない形式（mkv/webm/avi）・破損は nil のまま
                    // 既存の coverFailures 経路に落ちる（取り込みは続く）。
                    coverDataOverride = try? await VideoFrameExtractor.autoCoverData(url: url, maxPixelSize: 1200)
                } else if BookCategory.classify(path: url.path, userExtensions: userExtensions) == .image {
                    // Phase 2.5g+h+i fixup v1: 単独 image を追加した場合、その image を
                    // そのまま thumbnail として使う (resize は CoverImageResizer で 1200 px 化)。
                    pageCount = 1
                    if let raw = try? Data(contentsOf: url) {
                        coverDataOverride = CoverImageResizer.resizeJPEG(raw, maxPixelSize: 1200)
                    }
                }

                // Codex Finding 3: ディレクトリ候補は importable ページ 0 件なら insert しない。
                // アーカイブ*ファイル*（isDir==false）はここでゲートしない — 既存挙動どおり
                // 0-page でも insert される（本 Finding のスコープ外）。
                var isDirCandidate: ObjCBool = false
                _ = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirCandidate)
                if isDirCandidate.boolValue, pageCount == 0 {
                    result.failed.append((url, BookImportError.folderHasNoImportablePages))
                    continue
                }

                // 2. bookType を確定 (自動分類 ON 時は BookTypeClassifier、OFF 時は旧挙動)。
                // G26 Codex Minor #2: 打ち切り読みのページ数は bookType 自動分類にも渡さない。
                // bookType も DB に永続化され、しかも修復後に見直されない（pages と違って
                // 「次回オープンで収束する」経路が無い）ため、pages と同じ規則を適用する。
                let bookType: Int
                if autoClassifyEnabled {
                    bookType = BookTypeClassifier.autoClassify(
                        url: url,
                        pageCount: addedArchiveUnreadable ? nil : TruncatedReadPolicy.pageCountForClassification(
                            livePageCount: pageCount, truncated: pageCountTruncated),
                        thickThreshold: thickThreshold,
                        userExtensions: userExtensions
                    )
                } else {
                    // 旧挙動: フォルダ → 3、それ以外 → 0
                    var isDir: ObjCBool = false
                    _ = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                    bookType = isDir.boolValue ? 3 : 0
                }

                // 3. insert (bookType を引数で渡す)
                // G48: EPUB はメタデータを読み、空の欄だけ埋める（読めなくても取り込みは続ける）。
                var epubInfo: EPUBBookInfo? = nil
                if url.pathExtension.lowercased() == "epub", let reader = EPUBAdapter.reader {
                    epubInfo = await Self.epubInfo(reader: reader, url: url)
                }
                let id = try insertBookRecord(for: url, bookType: bookType, epubInfo: epubInfo, preferEPUBTitle: preferEPUBTitle)
                result.addedIDs.append(id)

                if let pagesToWrite = TruncatedReadPolicy.pageCountToWrite(
                    livePageCount: pageCount, truncated: pageCountTruncated
                ) {
                    try? database.updateBookPages(id: id, newPages: pagesToWrite)
                }

                // 4. stale thumbnail を掃除してから cover 書き出し
                let bookThumbDir = thumbnailsDir.appendingPathComponent(String(id))
                let staleThumb = bookThumbDir.appendingPathComponent("thumbnail.jpg")
                if FileManager.default.fileExists(atPath: staleThumb.path) {
                    try? FileManager.default.removeItem(at: staleThumb)
                    Self.logger.warning("Pre-write: removed stale thumbnail.jpg for book \(id)")
                }

                if let cover = coverDataOverride {
                    // 表紙 data override 経路 — PDF・単独画像は PDFBookContent.coverJPEG /
                    // CoverImageResizer.resizeJPEG のいずれかで生成済で 1200 px 上限を保証。
                    // EPUB は EPUBReading.coverImageData(maxPixelSize: 1200) に任せる
                    // （契約上は JPEG/PNG）。
                    do {
                        try FileManager.default.createDirectory(at: bookThumbDir, withIntermediateDirectories: true)
                        try cover.write(to: staleThumb)
                    } catch {
                        Self.logger.warning("Cover write failed for \(url.lastPathComponent): \(error.localizedDescription)")
                        result.coverFailures.append(url)
                    }
                } else if addedCategory == nil, let extractor = archiveExtractor {
                    // 画像 first hit (現行) — CoverRefresher が B19 1200 px resize を担当
                    // （足した拡張子の本は上で `extractCoverData` を試し済み。同じ抽出を繰り返さない）
                    do {
                        try await CoverRefresher.regenerate(
                            bookID: id,
                            sourceURL: url,
                            preferredName: nil,
                            thumbnailsDirURL: thumbnailsDir,
                            extractor: extractor
                        )
                    } catch {
                        Self.logger.warning("Cover extract failed for \(url.lastPathComponent): \(error.localizedDescription)")
                        result.coverFailures.append(url)
                    }
                } else {
                    // Unsupported format for cover extraction — not an error, just no thumbnail
                    result.coverFailures.append(url)
                }
            } catch {
                result.failed.append((url, error))
            }
        }
        return result
    }

    /// Builds a BookRecord from the URL and inserts it, returning the auto-assigned row id.
    /// `bookType` は caller 側で自動分類済みの値を渡す (Phase 2.5g).
    private func insertBookRecord(for url: URL, bookType: Int, epubInfo: EPUBBookInfo? = nil, preferEPUBTitle: Bool) throws -> Int {
        let basename = url.deletingPathExtension().lastPathComponent
        // Parse format fields for non-title metadata (author, genre, keywords, etc.).
        // Title is always set to basename verbatim — FilenameFormatter reverse-parse may split
        // "Naruto Vol.7" into title="Naruto Vol" + volume=7, which is wrong for the title field.
        // B2 reverse-parser principle: title is immutable; only series/volume are auto-extracted.
        let fields = FilenameFormatter.makeBookFields(fromBasename: basename, with: format)

        var isDir: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)

        // fileType だけ caller 側で確定 (bookType は引数で受け取る — Phase 2.5g)
        let fileType: Int
        if isDir.boolValue {
            fileType = FileTypeCode.folder
        } else {
            let ext = url.pathExtension.lowercased()
            switch ext {
            case "cbr", "rar":
                fileType = FileTypeCode.rar
            case "7z", "cb7":
                fileType = FileTypeCode.sevenZ
            default:
                fileType = FileTypeCode.zip
            }
        }

        // Use fields[.title] when the format successfully extracted a title token (e.g., custom
        // format "(@genre) [@author] @title" correctly isolates the title from surrounding metadata).
        // Fall back to basename when fields[.title] is nil or empty (parse failed / no @title token).
        //
        // Previously this was unconditionally `basename` (commit 312e33d) to avoid a "double-strip"
        // bug where FilenameFormatter.parse() called deletingPathExtension internally, truncating
        // "Naruto Vol.7" → "Naruto Vol". That internal strip has been removed from parse(); stems
        // are now parsed verbatim, so using fields[.title] is safe again.
        let resolvedTitle: String
        if let fieldTitle = fields[.title], !fieldTitle.isEmpty {
            resolvedTitle = fieldTitle
        } else {
            resolvedTitle = basename
        }
        let parsed = FilenameParser.parse(title: resolvedTitle, filename: url.lastPathComponent)

        // G54-S4: 設定が ON のときだけ EPUB の題名を優先する。
        // 既定（false）では今までどおり、ファイル名から作った題名（`resolvedTitle`）が勝つ
        // （`EPUBMetadataMerge.merged` は「既存値が空でなければ既存」なので、実質 EPUB の題名は使われない）。
        // 合成規則そのものは変えない（著者が同じ規則を使っており、著者の扱いは変えないため）。
        let mergedTitle: String
        if preferEPUBTitle, let fromEPUB = epubInfo?.title,
           !fromEPUB.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            mergedTitle = fromEPUB
        } else {
            mergedTitle = EPUBMetadataMerge.merged(existing: resolvedTitle, fromEPUB: epubInfo?.title) ?? resolvedTitle
        }

        let record = BookRecord(
            id: 0,  // placeholder — insertBookReturningID uses auto-assign (omits id column)
            title: mergedTitle,
            author: EPUBMetadataMerge.merged(existing: fields[.author], fromEPUB: epubInfo?.author),
            genre: fields[.genre],
            path: url.path,
            coverImagePath: "",
            dateAdded: Date(),
            bookType: bookType,
            fileType: fileType,
            keywordA: fields[.keywordA],
            keywordB: fields[.keywordB],
            neta: fields[.relation],
            series: parsed.series,
            volume: parsed.volume
        )
        let id = try database.insertBookReturningID(record)
        // G48-2b: BookRecord（StackroomFormat）は per-book pageDirection を持たないため
        // （import 経路の`insertBookReturningID`は page_direction 列自体を書かない）、
        // EPUB から読めた綴じ方向は挿入後に updatePageDirection で書き戻す。`.unknown` は
        // 写像が nil を返すので、既存の「未設定＝既定に従う」を上書きしない。
        // best-effort（`try?`）: 行は既に insert 済みなので、この書き戻しが失敗しても import 自体は
        // 失敗として扱わない（他の post-insert 書き戻し `updateBookPages` と同じ流儀）。
        // 失敗時は既定の綴じ方向にフォールバックするだけで実害は無い。
        if let epubInfo, let direction = EPUBPageDirectionMapping.pageDirection(from: epubInfo.readingDirection) {
            try? database.updatePageDirection(bookID: id, direction: direction)
        }
        return id
    }
}

extension BookImporter {
    /// G68: EPUB の表紙を読む（失敗は nil）。取り込みは「走り出した 1 冊は最後までやる」（G36）ので、
    /// 呼び出し元の取り消しを継がない detached で読む。Washi 1.25.0 以降の reader は取り消された
    /// Task で失敗するため、継ぐと中断の直前に始まった 1 冊が表紙なしで登録される。
    static func epubCoverData(reader: any EPUBReading, url: URL) async -> Data? {
        await Task.detached { try? await reader.coverImageData(url: url, maxPixelSize: 1200) }.value
    }

    /// G68: EPUB のメタデータを読む（失敗は nil）。取り消しを継がない理由は `epubCoverData` と同じ。
    static func epubInfo(reader: any EPUBReading, url: URL) async -> EPUBBookInfo? {
        await Task.detached { try? await reader.open(url: url) }.value
    }
}
