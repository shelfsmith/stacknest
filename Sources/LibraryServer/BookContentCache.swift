// SPDX-License-Identifier: MIT
import Foundation
import LibraryStore
import AppCore
import StackNestL10n

/// 本ごとの BookContent ハンドルを TTL 付きで保持（アーカイブ再オープン排除・spec §3.3）。
/// key は (libraryUUID, bookID)。アクセスごとに鮮度を更新し、期限切れは次回アクセス時に掃除。
/// 保持する数が `maxEntries` を超えたら、最後に使ったのが古い順に手放す。手放すのはここの参照だけで、
/// 本を閉じるのは content の deinit なので、使っている人は最後まで読める。
/// 本を開く処理は actor の外で走らせ、同じ本・同じ基準の要求は 1 回の結果を分け合う。
public actor BookContentCache {
    /// row の content 基準（path/mtime/size）。bookETag（ContentEndpoints.swift）と同じ
    /// 3 信号源を使い、relink 後の再構築判定と ETag の変化が食い違わないようにする（G4d 層0）。
    /// mtime/size は effectiveFileStat 経由（＝フォルダブックは nil のとき request 時 stat で埋める）。
    /// これを bookETag と共有しないと、ETag だけが動いてサーバ自身が持つ FolderBookContent の
    /// キャッシュは古いままという食い違いが起きる（最終レビュー Finding 1）。
    private struct Basis: Hashable {
        let path: String?
        let mtime: Double?
        let size: Int64?
        /// G64 Codex fix: content を作ったときの足した拡張子の一覧。変われば作り直す
        /// （.tgz を登録する前に作った圧縮 tar 不可の content を、登録後も返し続けない）。
        let userExtensions: UserExtensionMap
    }

    private struct Entry {
        let content: any BookContent
        var lastAccess: ContinuousClock.Instant
        /// 使った順の通し番号（手放す順を決める）。
        var lastUse: Int
        let basis: Basis
    }

    /// 開いている途中のもの。基準が違えば別に開く。
    private struct OpeningKey: Hashable {
        let key: String
        let basis: Basis
    }

    private struct Opening {
        let task: Task<any BookContent, any Error>
        var waiting = 1
        /// 開いている間に、同じ本が違う基準で頼まれた。終わっても残さない。
        var isOutdated = false
    }

    private var entries: [String: Entry] = [:]
    private var openings: [OpeningKey: Opening] = [:]
    private var useCount = 0
    private let ttl: Duration
    private let clock = ContinuousClock()
    /// 開いたまま保持する本の数の上限。
    nonisolated let maxEntries: Int
    /// 本を開く処理（確かめた実体のパスと、足した拡張子の一覧）。
    private let makeContent: @Sendable (String, UserExtensionMap) throws -> any BookContent
    /// G64: 本を作るときの足した拡張子の一覧（書庫を持つ Mac の一覧。`LibraryServerConfig.userExtensions`）。
    private let userExtensions: @Sendable () -> UserExtensionMap

    public init(ttlSeconds: Int,
                maxEntries: Int = RequestLimits().openBooks,
                userExtensions: @escaping @Sendable () -> UserExtensionMap = { UserExtensionStore.shared.snapshot },
                makeContent: @escaping @Sendable (String, UserExtensionMap) throws -> any BookContent = {
                    try BookContentFactory.make(path: $0, userExtensions: $1)
                }) {
        self.ttl = .seconds(ttlSeconds)
        self.maxEntries = maxEntries
        self.userExtensions = userExtensions
        self.makeContent = makeContent
    }

    /// 開き終わるのを待っている要求の数。
    var waitingRequests: Int { openings.values.reduce(0) { $0 + $1.waiting } }

    /// `servedBundles`: 配信中のすべての書庫のバンドル。行のパスを開く前の確かめ（`BookFileGuard.openableURL`）に使う。
    public func content(for row: BookRow, libraryUUID: String, servedBundles: [URL]) async throws -> any BookContent {
        try await contentAndETag(for: row, libraryUUID: libraryUUID, servedBundles: servedBundles).content
    }

    /// content と、それと**同じ 1 回の effectiveFileStat 呼び出し**から作った ETag 文字列を
    /// 一緒に返す（Finding 2）。
    ///
    /// 修正前は manifest/pages ハンドラが `contentCache.content(for:libraryUUID:)`（内部で
    /// effectiveFileStat を呼ぶ）と、その**後で別に** `bookETag(for: row)`（内部でもう一度
    /// independently に effectiveFileStat を呼ぶ）の 2 回、ディレクトリを stat していた。
    /// フォルダ本は request 時に毎回ディレクトリを stat する（effectiveFileStat のコメント参照）
    /// ため、この 2 回の stat の間にディレクトリが変化すると、advertise した ETag が実際に
    /// 返したページ数/バイトと対応しなくなる。
    /// ここで mtime/size を 1 回だけ取得し、content 用の Basis と ETag 文字列の両方をそこから
    /// 組み立てることで、呼び出し側（manifest/pages ハンドラ）は二度と `bookETag(for: row)` を
    /// 呼び直す必要がなくなる＝食い違いの余地自体を無くす。
    /// ETag のフォーマットは `bookETag(for:)`（ContentEndpoints.swift）と**バイト完全一致**——
    /// 同じ (row.id, mtime, size, pathHash) から同じ文字列規則で組み立てるため、変化していない
    /// 本では常に同じ値になる（全クライアントの immutable キャッシュを壊さない）。
    ///
    /// G64: content の再利用判定（Basis）には path/mtime/size に加えて**足した拡張子の一覧**も入る。
    /// 一覧が変われば（登録・解除・種類の付け替え）作り直す。ETag には一覧を入れない（本のバイトは
    /// 変わらないので、変化していない本の ETag は一覧の変更をまたいで同じ値のまま）。
    /// 返す `userExtensions` は content を作った（または再利用を許した）のと同じ 1 回のスナップショットで、
    /// 呼び出し側（manifest の format 分類）はこれを使う。
    ///
    /// 行のパスは、キャッシュを使う前に毎回 `BookFileGuard.openableURL` で確かめ、断られたら
    /// `BookFileGuard.Refused` を投げる（ハンドラは 404 にする）。原本が無いときは今どおり
    /// `BookContentError.invalidPath`（ハンドラは今どおり 500）。content は確かめで得た
    /// 実体のパスで作る。再利用の判定（Basis）と ETag は保存された行の値のまま（変化していない本の ETag を変えない）。
    public func contentAndETag(
        for row: BookRow, libraryUUID: String, servedBundles: [URL]
    ) async throws -> (content: any BookContent, etag: String, userExtensions: UserExtensionMap) {
        guard let openable = BookFileGuard.openableURL(for: row, servedBundles: servedBundles) else {
            // A row with no path keeps the previous error; only a refused path is reported as refused.
            guard row.path?.isEmpty == false else { throw BookContentError.invalidPath(row.path ?? "(nil)") }
            throw BookFileGuard.Refused()
        }
        let key = "\(libraryUUID)/\(row.id)"
        let now = clock.now
        // 期限切れエントリの掃除（呼び出しごとの軽量 sweep）
        entries = entries.filter { now - $0.value.lastAccess < ttl }
        let (mtime, size) = effectiveFileStat(for: row)
        // 1 リクエスト 1 スナップショット: content の構築・cache 判定・呼び出し側の分類
        // （manifest の format）が同じ一覧を使う。
        let extensions = userExtensions()
        let basis = Basis(path: row.path, mtime: mtime, size: size, userExtensions: extensions)
        let etag = Self.etagString(rowID: row.id, path: row.path, mtime: mtime, size: size)
        // An open still running for another basis of this book must not end up in the cache.
        for other in openings.keys where other.key == key && other.basis != basis {
            openings[other]?.isOutdated = true
        }
        if var entry = entries[key], entry.basis == basis {
            entry.lastAccess = now
            entry.lastUse = nextUse()
            entries[key] = entry
            return (entry.content, etag, extensions)
        }
        // 未キャッシュ、または content 基準（path/mtime/size・足した拡張子の一覧）が変化した＝再構築。
        // 旧 Entry の強参照は開き終わって入れ替わるときに落ち、ArchiveBookContent→SequentialArchiveExtractor の deinit が
        // 走って temp が即掃除される（リモート temp TTL follow-up を相乗りでカバー）。
        let content = try await open(OpeningKey(key: key, basis: basis), row: row, path: openable.path)
        return (content, etag, extensions)
    }

    /// 本を actor の外で開いて結果を待つ。同じものを開いている途中なら、その結果を分け合う。
    /// 待つ要求が取り消されても open は止めず、その要求も open が終わるまで待つ（呼び出し側が持つ順番待ちの枠が、
    /// open の走っている間に空かない）。
    private func open(_ opening: OpeningKey, row: BookRow, path: String) async throws -> any BookContent {
        if let running = openings[opening]?.task {
            openings[opening]?.waiting += 1
            return try await running.value
        }
        // A detached task does not inherit task-local values, so carry the request language over.
        let language = L10nLang.requestOverride
        let task = Task.detached { [makeContent, userExtensions] () async throws -> any BookContent in
            let basis = opening.basis
            let result = Result {
                try L10nLang.$requestOverride.withValue(language) { try makeContent(path, basis.userExtensions) }
            }
            let (mtime, size) = effectiveFileStat(for: row)
            let isCurrent = basis == Basis(path: row.path, mtime: mtime, size: size, userExtensions: userExtensions())
            // Settle before the task ends: a caller that got the result finds the cache already updated.
            await self.finish(opening, result: result, isCurrent: isCurrent)
            return try result.get()
        }
        openings[opening] = Opening(task: task)
        return try await task.value
    }

    /// 開き終わったものを途中の表から外し、成功していて基準が変わっていなければ保持する。失敗は覚えない。
    private func finish(_ opening: OpeningKey, result: Result<any BookContent, any Error>, isCurrent: Bool) {
        let isOutdated = openings.removeValue(forKey: opening)?.isOutdated ?? true
        guard case .success(let content) = result, isCurrent, !isOutdated else { return }
        entries[opening.key] = Entry(
            content: content, lastAccess: clock.now, lastUse: nextUse(), basis: opening.basis)
        while entries.count > maxEntries, let oldest = entries.min(by: { $0.value.lastUse < $1.value.lastUse }) {
            entries[oldest.key] = nil
        }
    }

    private func nextUse() -> Int {
        useCount += 1
        return useCount
    }

    /// `bookETag(for:)`（ContentEndpoints.swift）と同一の文字列規則。effectiveFileStat の
    /// 結果を呼び出し側から受け取る点だけが違う（Finding 2 の「1 回の stat から両方作る」ため）。
    private static func etagString(rowID: Int, path: String?, mtime: Double?, size: Int64?) -> String {
        let m = mtime ?? 0
        let s = size ?? 0
        let pathHash = String(fnv1aHash(path ?? ""), radix: 36)
        return "\"\(rowID)-\(Int(m))-\(s)-\(pathHash)\""
    }
}
