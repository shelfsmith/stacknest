// SPDX-License-Identifier: MIT
import Testing
import Foundation
@testable import StackNest
import AppCore
import LibraryServerAPI
import LibraryStore
import RemoteClient  // RemoteClientError は public なので @testable 不要

/// G25e: App 層（`RemoteLibraryState`）のユニットテスト。
///
/// **このターゲットが存在する理由**: G25d の実装中、`errorText = Self.message(for: e)` を
/// スクリプトで一括置換した際に `presentRemoteError` の本体まで置換され、**自己再帰**になった。
/// 失効以外のすべての通信エラーで無限再帰＝クラッシュする欠陥だったが、
/// コンパイラは自己再帰を警告せず、SPM の全テストは App ターゲットを見ないため素通りし、
/// 実機 smoke でもたまたま該当経路を踏まなかった。**レビューだけが検出できた。**
/// 同じ誤置換が再発しても気づけるよう、実際の `presentRemoteError` を呼ぶテストを置く。
///
/// **実行方法**: `cd App && xcodebuild test -scheme StackNest -destination 'platform=macOS' -derivedDataPath build`
///
/// **検出力は実証済み（G25e・巻き戻しを再現して確認）**:
/// - 自己再帰を戻すと `exit=65` / `** TEST FAILED **` /
///   `Restarting after unexpected exit, crash, or test timeout`。スタックオーバーフローなので
///   綺麗な assertion 失敗ではなく**テストプロセスのクラッシュ**として現れる点に注意。
/// - 表紙キャッシュの注入を無視する形に戻すと、`s.coverCache === injected` が失敗する。
///
/// **テストを足すときは「わざと壊して落ちること」まで確認すること。** 通ることは
/// 「テストが動く」証拠にすぎず、「目的の欠陥を捕まえる」証拠ではない
/// （G25e では、実パスの有無を観察する初版が**通るのに検出力ゼロ**だった）。
@MainActor
@Suite("RemoteLibraryState のエラー提示")
struct RemoteErrorPresentationTests {
    /// G25e: **ディスクを持たない表紙キャッシュ**（L2 を通さず NSCache のみ）。
    /// 既定の `RemotePageCache.shared` のままだと、テストを走らせるだけで
    /// `~/Library/Application Support/StackNest/RemoteCache/` に blobs / index.sqlite が作られる。
    private func makeMemoryOnlyCache() -> RemoteCoverCache {
        RemoteCoverCache(cache: nil, serverID: nil, libraryUUID: nil)
    }

    private func makeState(libraryToken: String?, locked: Bool = true,
                           coverCache: RemoteCoverCache? = nil) -> RemoteLibraryState {
        RemoteLibraryState(
            client: RemoteLibraryClient(baseURL: URL(string: "http://127.0.0.1:1/")!, deviceToken: "device"),
            serverID: UUID(), libraryUUID: "LIB-\(UUID().uuidString)",
            libraryName: "テスト", locked: locked, libraryToken: libraryToken,
            coverCache: coverCache ?? makeMemoryOnlyCache(),
            prefs: .temporary())
    }

    /// G25e: **注入した表紙キャッシュがそのまま使われる**ことを固定する。
    ///
    /// これが崩れると `RemotePageCache.shared` が使われ、テストを走らせるだけで
    /// 開発者・利用者の `~/Library/Application Support/StackNest/RemoteCache/` を作成／更新してしまう。
    ///
    /// **実パス（ディレクトリの有無）を観察する形は採らない** — 既にキャッシュがある環境や
    /// 並列実行では巻き戻しが起きても通ってしまい、検出力が無いため（Codex レビュー指摘）。
    /// 配線そのものを見れば、引数を消す巻き戻しはコンパイルが落ち、
    /// 引数を残して無視する巻き戻しはこの identity 検証が落ちる。
    @Test("注入した表紙キャッシュがそのまま使われる（実利用領域を汚さない）")
    func usesTheInjectedCoverCache() {
        let injected = makeMemoryOnlyCache()
        let s = makeState(libraryToken: "TOKEN", coverCache: injected)
        #expect(s.coverCache === injected)
    }

    @Test("★通常のエラーは赤字表示になり、トークンを失効させない（自己再帰の回帰検出）")
    func normalErrorShowsMessageAndKeepsToken() {
        let s = makeState(libraryToken: "TOKEN")
        // 自己再帰が復活していると、この呼び出しがスタックオーバーフローでクラッシュする。
        s.presentRemoteError(.offline)
        #expect(s.errorText != nil)
        #expect(s.libraryToken == "TOKEN")
    }

    @Test("種別ごとに固有の文言が出る（message(for:) を通っていること）")
    func messagesDifferPerError() {
        let s = makeState(libraryToken: "TOKEN")
        s.presentRemoteError(.offline)
        let offlineText = s.errorText
        s.presentRemoteError(.timeout)
        #expect(s.errorText != offlineText)
        #expect(s.libraryToken == "TOKEN")
    }

    @Test("権限不足の 403 ではトークンを捨てない（解錠フォームへ飛ばさない）")
    func plainForbiddenKeepsToken() {
        let s = makeState(libraryToken: "TOKEN")
        s.presentRemoteError(.forbidden)
        #expect(s.libraryToken == "TOKEN")
        #expect(s.errorText != nil)
    }

    @Test("★施錠ゲートの 403 はトークンを捨てて解錠フォームを復帰させる")
    func libraryLockedInvalidatesToken() {
        let s = makeState(libraryToken: "TOKEN")
        s.presentRemoteError(.libraryLocked)
        #expect(s.libraryToken == nil)   // これで isUnlockFormShown が真になる
        #expect(s.locked == true)
        #expect(s.errorText != nil)
    }

    @Test("鍵を持たずに開いた窓でも、後から施錠されたら解錠フォームを出す", arguments: [nil, "前の文"])
    func aLockWithoutATokenShowsTheUnlockForm(_ earlier: String?) {
        let s = makeState(libraryToken: nil, locked: false)
        s.errorText = earlier
        s.presentRemoteError(.libraryLocked)
        #expect(s.libraryToken == nil)
        #expect(s.locked == true)
        #expect(s.errorText == RemoteLibraryState.lockedWithoutKeyMessage)
    }

    @Test("解錠フォームが出ている間に届いた施錠の 403 は、出ている文を替えない", arguments: [nil, "パスワードが違います"])
    func aLockRefusalOnTheUnlockFormKeepsItsText(_ shown: String?) {
        let s = makeState(libraryToken: nil)
        s.errorText = shown
        s.presentRemoteError(.libraryLocked)
        #expect(s.locked == true)
        #expect(s.errorText == shown)
    }

    @Test("パスワード違いをほかの入口で出すときも、パスワードの文にする（鍵は捨てない）")
    func wrongPasswordHasItsOwnMessage() {
        let s = makeState(libraryToken: "TOKEN")
        s.presentRemoteError(.wrongPassword)
        #expect(s.errorText == "パスワードが違います")
        #expect(s.libraryToken == "TOKEN")
    }

    @Test("施錠の変更・解除の 429 はパスワードの試行の文、パスワード違いは現在のパスワードの文、ほかの 403 は確かめる所の文、残りは渡した文")
    func lockChangeFailureMessages() {
        let fallback = "fallback"
        let limited = RemoteLibraryState.lockChangeFailureMessage(for: RemoteClientError.server(429), fallback: fallback)
        let forbidden = RemoteLibraryState.lockChangeFailureMessage(for: RemoteClientError.forbidden, fallback: fallback)
        #expect(limited == RemoteLibraryState.passwordAttemptsLimitedMessage)
        let wrong = RemoteLibraryState.lockChangeFailureMessage(for: RemoteClientError.wrongPassword, fallback: fallback)
        #expect(limited == "パスワードの試行が多すぎます。しばらく待ってからやり直してください。")
        #expect(wrong == "現在のパスワードが違います")
        #expect(forbidden == "変更できませんでした。現在のパスワードか、権限・接続先の設定を確かめてください")
        #expect(RemoteLibraryState.lockChangeFailureMessage(for: RemoteClientError.server(500), fallback: fallback) == fallback)
        #expect(RemoteLibraryState.lockChangeFailureMessage(for: CancellationError(), fallback: fallback) == fallback)
    }
}

/// 決めた応答を順に返す URLProtocol（`<METHOD> <パスの末尾>` ごと。最後の応答は繰り返す）。
/// 決めていない `GET …/books` は空の一覧を返す（一覧の取り直しが通り、前の赤い帯を消すところまで本物と同じにする）。
final class RemoteRefusalStub: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        /// 非 nil なら、届いたことを `arrived` で知らせ、`release` まで応答を止める。
        var hold: Hold?
        /// 非 nil なら、応答せずにこの通信の失敗にする。
        var failure: URLError.Code?

        static func refused(_ status: Int, code: String?, message: String, retryAfter: String? = nil) -> Reply {
            var inner = ["message": message]
            if let code { inner["code"] = code }
            return Reply(status: status, headers: retryAfter.map { ["Retry-After": $0] } ?? [:],
                         body: try! JSONEncoder().encode(["error": inner]))
        }
        static func json(_ value: some Encodable) -> Reply {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            return Reply(body: try! encoder.encode(value))
        }
    }

    /// 応答の順番を入れ替える試験のための合図（時刻では待たない）。
    final class Hold: Sendable {
        let arrived: AsyncStream<Void>
        private let arrival: AsyncStream<Void>.Continuation
        private let gate = DispatchSemaphore(value: 0)
        init() { (arrived, arrival) = AsyncStream.makeStream() }
        func waitInStub() { arrival.yield(); gate.wait() }
        func release() { gate.signal() }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: [Reply]] = [:]
    nonisolated(unsafe) private static var received: [(key: String, body: Data?)] = []

    static func reset(_ replies: [String: [Reply]]) {
        lock.withLock { Self.replies = replies; received = [] }
    }
    static func count(_ key: String) -> Int { lock.withLock { received.filter { matches($0.key, key) }.count } }
    static func lastBody(_ key: String) -> Data? { lock.withLock { received.last { matches($0.key, key) }?.body } }

    /// `received` は "GET /api/v1/…/books"、`key` は "GET /books"（メソッドと、パスの末尾）。
    private static func matches(_ received: String, _ key: String) -> Bool {
        let a = received.split(separator: " "), b = key.split(separator: " ")
        return a[0] == b[0] && a[1].hasSuffix(b[1])
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let key = "\(request.httpMethod ?? "GET") \(request.url!.path)"
        let body = Self.readBody(request)
        let reply = Self.lock.withLock { () -> Reply in
            Self.received.append((key, body))
            guard let match = Self.replies.keys.first(where: { Self.matches(key, $0) }), var queue = Self.replies[match] else {
                return key.hasPrefix("GET ") && key.hasSuffix("/books")
                    ? .json(BookPageDTO(items: [], total: 0, page: 1, perPage: 100)) : Reply(status: 404)
            }
            let next = queue.count > 1 ? queue.removeFirst() : queue[0]
            Self.replies[match] = queue
            return next
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                       headerFields: reply.headers)!
        let respond: @Sendable () -> Void = {
            if let failure = reply.failure {
                self.client?.urlProtocol(self, didFailWithError: URLError(failure))
                return
            }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: reply.body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        // 止める応答は別のキューで待つ（読み込みのスレッドを塞ぐと、ほかの要求まで止まる）。
        if let hold = reply.hold {
            DispatchQueue.global().async { hold.waitInStub(); respond() }
        } else {
            respond()
        }
    }
    override func stopLoading() {}

    private static func readBody(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = stream.read(&buffer, maxLength: buffer.count)
            guard n > 0 else { return data }
            data.append(buffer, count: n)
        }
    }
}

/// サーバが上限で断ったとき（code の付いた 400・409・413・503）に、画面にサーバの文が出ること。
@MainActor
@Suite("リモートの上限の断りの表示", .serialized)
final class RemoteLimitPresentationTests {
    /// 表示の設定は使い捨ての領域に書く（アプリの設定の領域に残さない）。
    private let prefs = TemporaryDefaults("RemoteLimitPresentation")
    private let reason = "サーバが付けた理由の文"

    deinit { prefs.remove() }

    private func makeState(_ replies: [String: [RemoteRefusalStub.Reply]]) -> RemoteLibraryState {
        RemoteRefusalStub.reset(replies)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RemoteRefusalStub.self]
        let s = RemoteLibraryState(
            client: RemoteLibraryClient(baseURL: URL(string: "http://127.0.0.1:1/")!, deviceToken: "device",
                                        session: URLSession(configuration: cfg)),
            serverID: UUID(), libraryUUID: "LIB-\(UUID().uuidString)", libraryName: "テスト", locked: false,
            coverCache: RemoteCoverCache(cache: nil, serverID: nil, libraryUUID: nil),
            prefs: RemoteBrowsePreferences(defaults: prefs.defaults))
        s.tier = .admin
        return s
    }

    private func refused(_ status: Int, _ code: RequestLimitCode) -> RemoteRefusalStub.Reply {
        .refused(status, code: code.rawValue, message: reason)
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<2000 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func detail(id: Int, previous: BookPatchDTO?) -> BookDetailDTO {
        BookDetailDTO(id: id, title: "T", author: nil, genre: nil, path: nil, dateAdded: Date(timeIntervalSince1970: 0),
                      playDate: nil, bookType: 0, fileType: 0, pages: nil, lastPage: nil, rating: 0, unseen: false,
                      keywordA: nil, keywordB: nil, keywordC: nil, neta: nil, memo: nil, series: nil, volume: nil,
                      coverImageName: nil, coverCropRectJSON: nil, pageDirection: nil, previous: previous)
    }

    // MARK: 一覧

    @Test("一覧が混雑で断られたらサーバの文を出す")
    func listShowsTheReason() async {
        let (s, waits) = listState([busy("7")])
        await s.reload()
        #expect(s.errorText == reason)
        #expect(waits.seconds == [7])
        #expect(RemoteRefusalStub.count("GET /books") == 2)
    }

    private func listState(_ replies: [RemoteRefusalStub.Reply]) -> (RemoteLibraryState, Waits) {
        let s = makeState(["GET /books": replies])
        let waits = Waits()
        s.busyRetrySleep = { waits.add($0) }
        return (s, waits)
    }

    private func list(_ ids: Int...) -> RemoteRefusalStub.Reply {
        .json(BookPageDTO(items: ids.map {
            BookListItemDTO(id: $0, title: "本 \($0)", author: nil, series: nil, volume: nil, rating: 0, unseen: false,
                            bookType: 0, pages: nil, lastPage: nil, lastReadAt: nil,
                            dateAdded: Date(timeIntervalSince1970: 0), hasCover: false, coverVersion: nil)
        }, total: ids.count, page: 1, perPage: 100))
    }

    @Test("一覧は混雑のとき、伝えられた秒数の後に 1 回だけ取り直す")
    func listRetriesOnceWhenBusy() async {
        let (s, waits) = listState([busy("7"), list(1, 2)])
        await s.reload()
        #expect(s.books.map(\.id) == [1, 2])
        #expect(s.total == 2)
        #expect(s.errorText == nil)
        #expect(waits.seconds == [7])
        #expect(RemoteRefusalStub.count("GET /books") == 2)
    }

    @Test("待つ間に新しい読み込みが一覧を入れたら、古い方の結果も失敗も一覧と文を変えない",
          arguments: ["success", "busy", "failure"])
    func newerListLoadWins(_ older: String) async {
        let late = switch older {
        case "success": list(9)
        case "busy": busy("7")
        default: RemoteRefusalStub.Reply(status: 500)
        }
        let (s, _) = listState([busy("7"), list(1, 2), late])
        s.busyRetrySleep = { [weak s] _ in await s?.reload() }
        await s.reload()
        #expect(s.books.map(\.id) == [1, 2])
        #expect(s.total == 2)
        #expect(s.errorText == nil)
        #expect(RemoteRefusalStub.count("GET /books") == 3)
    }

    @Test("一覧の取り直しを待つ間に取り消されたら、取り直さず文も出さない", arguments: [true, false])
    func cancelledListRetryShowsNothing(_ sleepThrows: Bool) async {
        let (s, _) = listState([busy("7"), list(1)])
        s.busyRetrySleep = { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            if sleepThrows { throw CancellationError() }
        }
        await Task { await s.reload() }.value
        #expect(s.books.isEmpty)
        #expect(s.errorText == nil)
        #expect(RemoteRefusalStub.count("GET /books") == 1)
    }

    // MARK: 編集

    @Test("1 冊の編集")
    func singleEditShowsTheReason() async {
        let s = makeState(["PATCH /books/1": [refused(400, .valueTooLong)]])
        await s.applyRemotePatch(bookID: 1, patch: BookPatch(memo: "x"))
        #expect(s.errorText == reason)
    }

    @Test("複数の編集: 終わりの一覧の取り直しの後も文が残る")
    func batchEditShowsTheReason() async {
        let s = makeState(["PATCH /books/1": [refused(400, .valueTooLong)], "PATCH /books/2": [refused(400, .valueTooLong)]])
        s.startBatchEdit(ids: [1, 2], patch: BookPatch(memo: "x"))
        await waitFor { s.editSummary != nil }
        #expect(RemoteRefusalStub.count("GET /books") == 1)
        #expect(s.errorText == reason)
    }

    @Test("複数の編集: 理由の付かない失敗は今までどおり要約だけ")
    func batchEditWithoutAReasonShowsOnlyTheSummary() async {
        let s = makeState(["PATCH /books/1": [.init(status: 500)]])
        s.startBatchEdit(ids: [1], patch: BookPatch(memo: "x"))
        await waitFor { s.editSummary != nil }
        #expect(s.errorText == nil)
    }

    @Test("取り消し・やり直しが断られたとき")
    func undoAndRedoShowTheReason() async {
        var previous = BookPatchDTO()
        previous.memo = "old"
        let ok = RemoteRefusalStub.Reply.json(detail(id: 1, previous: previous))
        let s = makeState(["PATCH /books/1": [ok, refused(400, .valueTooLong), ok, refused(400, .valueTooLong)]])
        await s.applyRemotePatch(bookID: 1, patch: BookPatch(memo: "x"))
        #expect(s.errorText == nil)
        await s.undo()
        #expect(s.errorText == reason)
        #expect(s.canUndo)

        await s.undo()
        #expect(s.errorText == nil)
        #expect(s.canRedo)
        await s.redo()
        #expect(s.errorText == reason)
        #expect(s.canRedo)
    }

    // MARK: 削除（どの応答も失敗にする。成功させると共有のページのキャッシュに触る）

    @Test("複数の削除: 断られた理由を 1 つ出し、要約は今までどおり", arguments: ["forbidden", "limited"])
    func batchDeleteShowsTheReason(_ kind: String) async {
        let reply = kind == "forbidden"
            ? RemoteRefusalStub.Reply.refused(403, code: "trash_not_acceptable", message: reason) : refused(503, .busy)
        let s = makeState(["DELETE /books/1": [reply], "DELETE /books/2": [reply]])
        s.startBatchDelete(ids: [1, 2], trash: true)
        await waitFor { s.errorText != nil }
        #expect(s.errorText == reason)
        #expect(s.editSummary == [String(localized: "\(0) 件削除"), String(localized: "\(2) 件失敗")].joined(separator: " / "))
        #expect(RemoteRefusalStub.count("DELETE /books/1") == 1)
        #expect(RemoteRefusalStub.count("DELETE /books/2") == 1)
    }

    @Test("複数の削除: 理由の付かない失敗は今までどおり要約だけ")
    func batchDeleteWithoutAReasonShowsOnlyTheSummary() async {
        let s = makeState(["DELETE /books/1": [.init(status: 500)]])
        s.startBatchDelete(ids: [1], trash: true)
        await waitFor { s.editSummary != nil }
        #expect(s.errorText == nil)
    }

    @Test("複数の削除: 途中で届いた変更の通知による一覧の取り直しが、断られた理由を消さない")
    func batchDeleteReasonSurvivesTheLiveReload() async {
        let hold = RemoteRefusalStub.Hold()
        var reply = refused(503, .busy)
        reply.hold = hold
        let s = makeState(["DELETE /books/1": [reply]])
        s.startBatchDelete(ids: [1], trash: true)
        for await _ in hold.arrived { break }
        s.handleLiveEvent(.structureChanged(library: s.libraryUUID))
        hold.release()
        await waitFor { s.errorText != nil }
        // Longer than the window that gathers live events before the list is read again.
        try? await Task.sleep(for: .milliseconds(500))
        #expect(s.errorText == reason)
    }

    @Test("複数の削除: 終わりの一覧の取り直しの間に届いた変更の通知も、断られた理由を消さない")
    func batchDeleteReasonSurvivesAnEventDuringTheFinalReload() async {
        let hold = RemoteRefusalStub.Hold()
        var firstList = list(1)
        firstList.hold = hold
        let s = makeState(["DELETE /books/1": [refused(503, .busy)], "GET /books": [firstList, list(1)]])
        s.startBatchDelete(ids: [1], trash: true)
        for await _ in hold.arrived { break }
        s.handleLiveEvent(.structureChanged(library: s.libraryUUID))
        hold.release()
        await waitFor { s.errorText != nil }
        try? await Task.sleep(for: .milliseconds(500))
        #expect(s.errorText == reason)
    }

    @Test("複数の削除: 終わりの一覧の取り直しの間に別のまとめ操作が始まったら、理由を出さない")
    func batchDeleteSupersededDuringTheFinalReloadStaysQuiet() async {
        let reload = RemoteRefusalStub.Hold(), patch = RemoteRefusalStub.Hold()
        var firstList = list(1), edit = RemoteRefusalStub.Reply(status: 500)
        firstList.hold = reload
        edit.hold = patch
        let s = makeState(["DELETE /books/1": [refused(503, .busy)], "GET /books": [firstList, list(1)],
                           "PATCH /books/2": [edit]])
        s.startBatchDelete(ids: [1], trash: true)
        for await _ in reload.arrived { break }
        s.startBatchEdit(ids: [2], patch: BookPatch(memo: "x"))
        for await _ in patch.arrived { break }
        reload.release()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(s.errorText == nil)   // the edit is still running
        patch.release()
        await waitFor { s.editProgress == nil }
        #expect(s.errorText == nil)
    }

    @Test("複数の削除: 削除の間の通知の取り直しが、終わりの取り直しを追い越しても、断られた理由は残る")
    func batchDeleteReasonSurvivesAnOvertakingReload() async {
        let deletion = RemoteRefusalStub.Hold(), firstList = RemoteRefusalStub.Hold(), secondList = RemoteRefusalStub.Hold()
        var refusal = refused(503, .busy), slow = list(1), slower = list(1)
        refusal.hold = deletion
        slow.hold = firstList
        slower.hold = secondList
        let s = makeState(["DELETE /books/1": [refusal], "GET /books": [slow, slower, list(1)]])
        s.startBatchDelete(ids: [1], trash: true)
        for await _ in deletion.arrived { break }
        // The notice of a book that was already deleted (a notice of a change reads the list again the same way).
        s.handleLiveEvent(.bookChanged(library: s.libraryUUID, bookID: 2))
        deletion.release()
        for await _ in firstList.arrived { break }
        // Longer than the window that gathers live events.
        try? await Task.sleep(for: .milliseconds(400))
        firstList.release()
        try? await Task.sleep(for: .milliseconds(100))
        secondList.release()
        await waitFor { s.errorText != nil }
        try? await Task.sleep(for: .milliseconds(500))
        #expect(s.errorText == reason)
    }

    @Test("複数の削除: どう終わっても、その後の変更の通知で一覧を取り直す",
          arguments: ["failure", "refused", "locked", "cancelled", "superseded"])
    func liveChangesAreReadAfterABatchDelete(_ ending: String) async {
        let deletion = RemoteRefusalStub.Hold()
        var reply = switch ending {
        case "refused": refused(503, .busy)
        case "locked": lockedReply
        default: RemoteRefusalStub.Reply(status: 500)
        }
        reply.hold = deletion
        let s = makeState(["DELETE /books/1": [reply], "PATCH /books/2": [.init(status: 500)]])
        s.startBatchDelete(ids: [1], trash: true)
        for await _ in deletion.arrived { break }
        if ending == "cancelled" { s.cancelActiveBatch() }
        if ending == "superseded" { s.startBatchEdit(ids: [2], patch: BookPatch(memo: "x")) }
        deletion.release()
        await waitFor { s.editSummary != nil }
        try? await Task.sleep(for: .milliseconds(300))
        let before = RemoteRefusalStub.count("GET /books")
        s.handleLiveEvent(.bookChanged(library: s.libraryUUID, bookID: 2))
        await waitFor { RemoteRefusalStub.count("GET /books") > before }
        #expect(RemoteRefusalStub.count("GET /books") == before + 1)
    }

    @Test("複数の削除: 鍵を持たずに開いた窓で後から施錠されていたら、施錠の文を出す")
    func batchDeleteWithoutAKeySaysTheLibraryIsLocked() async {
        let s = makeState(["DELETE /books/1": [lockedReply]])
        s.startBatchDelete(ids: [1], trash: true)
        await waitFor { s.editSummary != nil }
        #expect(s.locked)
        #expect(s.errorText == RemoteLibraryState.lockedWithoutKeyMessage)
    }

    @Test("複数の削除: 書庫が施錠されていたら残りを送らず、解錠のフォームへ戻す")
    func batchDeleteStopsWhenTheLibraryIsLocked() async {
        let s = makeState(["DELETE /books/1": [lockedReply], "DELETE /books/2": [lockedReply]])
        s.libraryToken = "KEY"
        s.startBatchDelete(ids: [1, 2], trash: true)
        await waitFor { s.editSummary != nil }
        #expect(RemoteRefusalStub.count("DELETE /books/1") + RemoteRefusalStub.count("DELETE /books/2") == 1)
        #expect(s.libraryToken == nil)
        #expect(s.locked)
        #expect(s.errorText == RemoteLibraryState.message(for: .libraryLocked))
    }

    @Test("複数の削除: 後から始まった別のまとめ操作の表示を、前の削除の理由で上書きしない")
    func supersededBatchDeleteDoesNotShowItsReason() async {
        let first = RemoteRefusalStub.Hold(), second = RemoteRefusalStub.Hold()
        var refusal = refused(503, .busy), edit = RemoteRefusalStub.Reply(status: 500)
        refusal.hold = first
        edit.hold = second
        let s = makeState(["DELETE /books/1": [refusal], "PATCH /books/2": [edit]])
        s.startBatchDelete(ids: [1], trash: true)
        for await _ in first.arrived { break }
        s.startBatchEdit(ids: [2], patch: BookPatch(memo: "x"))
        for await _ in second.arrived { break }
        first.release()
        second.release()
        await waitFor { s.editSummary != nil }
        #expect(s.errorText == nil)
        #expect(s.editSummary?.contains(String(localized: "\(0) 件更新")) == true)
    }

    // MARK: 本を開くときの manifest

    /// 施錠ゲートの 403。
    private var lockedReply: RemoteRefusalStub.Reply { .init(status: 403, headers: ["X-Library-Locked": "1"]) }

    private func openState(_ replies: [RemoteRefusalStub.Reply]) -> (RemoteLibraryState, Waits, BookListItemDTO) {
        let s = makeState(["GET /manifest": replies])
        let waits = Waits()
        s.busyRetrySleep = { waits.add($0) }
        let book = BookListItemDTO(id: 1, title: "本", author: nil, series: nil, volume: nil, rating: 0, unseen: false,
                                   bookType: 0, pages: nil, lastPage: nil, lastReadAt: nil,
                                   dateAdded: Date(timeIntervalSince1970: 0), hasCover: false, coverVersion: nil,
                                   filename: "a.zip")
        return (s, waits, book)
    }

    /// 内蔵ビューアの道で開く。「開き中」が残らないことも確かめる。
    private func openBuiltIn(_ s: RemoteLibraryState, _ book: BookListItemDTO) async {
        let identity = ViewerIdentity.remote(serverID: s.serverID.uuidString, libraryUUID: s.libraryUUID, bookID: book.id)
        #expect(ViewerWindowRegistry.shared.beginOpen(identity))
        await s.runBuiltInOpen(book: book, identity: identity, resumeDirect: true, handedManifest: nil,
                               downloaded: nil, offline: nil)
        #expect(ViewerWindowRegistry.shared.beginOpen(identity), "「開き中」が残っている")
        ViewerWindowRegistry.shared.cancelOpen(identity)
    }

    /// 0 ページの本にして、窓を開かずに manifest が取れたことを確かめる。
    private var emptyBook: RemoteRefusalStub.Reply {
        .json(ManifestDTO(pageCount: 0, direction: "ltr", format: "archive", etag: "e"))
    }

    @Test("内蔵: 混雑なら伝えられた秒数の後に 1 回だけ取り直して開く")
    func builtInOpenRetriesOnceWhenBusy() async {
        let (s, waits, book) = openState([busy("7"), emptyBook])
        await openBuiltIn(s, book)
        #expect(waits.seconds == [7])
        #expect(RemoteRefusalStub.count("GET /manifest") == 2)
        #expect(s.errorText == String(localized: "本を開けませんでした（0ページ）"))
    }

    @Test("内蔵: 2 回とも混雑ならサーバの文を出す")
    func builtInOpenShowsTheBusyReason() async {
        let (s, _, book) = openState([busy("7")])
        await openBuiltIn(s, book)
        #expect(RemoteRefusalStub.count("GET /manifest") == 2)
        #expect(s.errorText == reason)
    }

    @Test("内蔵: 書庫が施錠されていたら解錠のフォームへ戻す")
    func builtInOpenReturnsToTheUnlockForm() async {
        let (s, _, book) = openState([lockedReply])
        s.libraryToken = "KEY"
        await openBuiltIn(s, book)
        #expect(RemoteRefusalStub.count("GET /manifest") == 1)
        #expect(s.libraryToken == nil)
        #expect(s.locked)
        #expect(s.errorText == RemoteLibraryState.message(for: .libraryLocked))
    }

    @Test("内蔵: ほかの失敗は取り直さず、今までの文")
    func builtInOpenKeepsTheMessageForOtherFailures() async {
        let (s, waits, book) = openState([.init(status: 500)])
        await openBuiltIn(s, book)
        #expect(waits.seconds.isEmpty)
        #expect(RemoteRefusalStub.count("GET /manifest") == 1)
        #expect(s.errorText == String(localized: "本を開けませんでした"))
    }

    @Test("内蔵: 取り直しを待つ間に取り消されたら、取り直さず何も出さない")
    func builtInOpenCancelledWhileWaitingStaysQuiet() async {
        let (s, _, book) = openState([busy("7"), emptyBook])
        s.busyRetrySleep = { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            throw CancellationError()
        }
        await Task { await openBuiltIn(s, book) }.value
        #expect(RemoteRefusalStub.count("GET /manifest") == 1)
        #expect(s.errorText == nil)
    }

    @Test("外部ビューアへ渡す道: 混雑の文と施錠は内蔵ビューアへ倒さずに出し、ほかの失敗は今までどおり内蔵へ",
          arguments: ["busy", "locked", "failure"])
    func byReferenceOpenShowsTheRefusal(_ kind: String) async {
        let reply = switch kind {
        case "busy": busy("7")
        case "locked": lockedReply
        default: RemoteRefusalStub.Reply(status: 500)
        }
        let (s, _, book) = openState([reply])
        s.libraryToken = "KEY"
        s.offlineLastPageOverride = { _ in nil }
        var builtIn = 0
        s.builtInOpenOverride = { _, _ in builtIn += 1 }
        await s.openByReference(book: book, resumeDirect: true, handedManifest: nil)
        #expect(builtIn == (kind == "failure" ? 1 : 0))
        #expect(s.errorText == ["busy": reason, "locked": RemoteLibraryState.message(for: .libraryLocked)][kind])
        #expect((s.libraryToken == nil) == (kind == "locked"))
        #expect(RemoteRefusalStub.count("GET /manifest") == (kind == "busy" ? 2 : 1))
    }

    /// 施錠で断られた本を、内蔵の道か外部ビューアへ渡す道で開く。
    private func openLockedBook(byReference: Bool, libraryToken: String?) async -> RemoteLibraryState {
        let (s, _, book) = openState([lockedReply])
        s.libraryToken = libraryToken
        if byReference {
            s.offlineLastPageOverride = { _ in nil }
            s.builtInOpenOverride = { _, _ in Issue.record("内蔵ビューアへ倒れた") }
            await s.openByReference(book: book, resumeDirect: true, handedManifest: nil)
        } else {
            await openBuiltIn(s, book)
        }
        return s
    }

    @Test("鍵を持たずに開いた窓で後から施錠された本を開くと、施錠の文を出して解錠のフォームにする", arguments: [false, true])
    func lockedOpenWithoutAKeyShowsTheUnlockForm(_ byReference: Bool) async {
        let s = await openLockedBook(byReference: byReference, libraryToken: nil)
        #expect(s.locked)
        #expect(s.errorText == RemoteLibraryState.lockedWithoutKeyMessage)
    }

    @Test("鍵のある窓では、施錠の文を出して解錠のフォームへ戻す", arguments: [false, true])
    func lockedOpenWithAKeyReturnsToTheUnlockForm(_ byReference: Bool) async {
        let s = await openLockedBook(byReference: byReference, libraryToken: "KEY")
        #expect(s.errorText == RemoteLibraryState.message(for: .libraryLocked))
        #expect(s.libraryToken == nil)
        #expect(s.locked)
    }

    @Test("鍵を持たずに開いた窓では、前の文が残っていても、施錠の文に替える")
    func lockedOpenWithoutAKeyReplacesAnEarlierMessage() async {
        let (s, _, book) = openState([lockedReply])
        s.errorText = "前の文"
        await openBuiltIn(s, book)
        #expect(s.locked)
        #expect(s.errorText == RemoteLibraryState.lockedWithoutKeyMessage)
    }

    @Test("鍵のある窓で続けて断られても、後の 1 つが施錠の文を替えない")
    func secondLockedOpenKeepsTheLockMessage() async {
        let (s, _, book) = openState([lockedReply])
        s.libraryToken = "KEY"
        await openBuiltIn(s, book)
        await openBuiltIn(s, book)
        #expect(RemoteRefusalStub.count("GET /manifest") == 2)
        #expect(s.errorText == RemoteLibraryState.message(for: .libraryLocked))
    }

    @Test("施錠の間に空になった詳細は、一覧の画面に戻ったら選んでいる本で取り直す", arguments: ["unlocked", "lockRemoved"])
    func theDetailsComeBackAfterALock(_ way: String) async {
        let shown = RemoteRefusalStub.Reply.json(detail(id: 1, previous: nil))
        let s = makeState(["GET /books": [list(1)], "GET /books/1/detail": [shown, lockedReply, shown]])
        s.libraryToken = "KEY"
        await s.selectBook(1)
        #expect(s.detail?.id == 1)
        await s.selectBook(1)
        s.invalidateLibraryToken()
        #expect(isLockedOut(s))
        #expect(s.detail == nil)
        #expect(s.selection == 1)
        if way == "unlocked" { s.libraryToken = "NEW" } else { s.locked = false }
        await s.loadForBrowsing()
        #expect(s.books.map(\.id) == [1])
        #expect(s.detail?.id == 1)
    }

    @Test("一覧の画面が出たとき、本を選んでいなければ詳細は取らない")
    func noDetailsAreFetchedWithoutASelection() async {
        let s = makeState(["GET /books": [list(1)]])
        await s.loadForBrowsing()
        #expect(s.books.map(\.id) == [1])
        #expect(RemoteRefusalStub.count("GET /books/1/detail") == 0)
        #expect(s.detail == nil)
    }

    @Test("ダウンロード済みの本は、混雑でも施錠でも待たずに手元のコピーで開く", arguments: ["busy", "locked"])
    func downloadedBookStillOpensTheLocalCopy(_ kind: String) async {
        let (s, waits, book) = openState([kind == "busy" ? busy("7") : lockedReply])
        s.libraryToken = "KEY"
        s.offlineLastPageOverride = { _ in 3 }
        s.downloadedManifestWaitLimit = .seconds(600)
        var builtIn = 0
        s.builtInOpenOverride = { _, _ in builtIn += 1 }
        await s.openByReference(book: book, resumeDirect: true, handedManifest: nil)
        #expect(builtIn == 1)
        #expect(waits.seconds.isEmpty)
        #expect(RemoteRefusalStub.count("GET /manifest") == 1)
        #expect(s.errorText == nil)
        #expect(s.libraryToken == "KEY")
    }

    // MARK: スタンプ・棚・走査

    @Test("スタンプの適用と消去: 一覧の取り直しの後も文が残る")
    func stampShowsTheReason() async {
        let field = StampField.allCases[0]
        for clear in [false, true] {
            let s = makeState(["POST /books/stamp": [refused(400, .valueTooLong)]])
            s.multiSelection = [1, 2]
            if clear { s.clearStamp(field: field) } else { s.applyStamp(field: field, value: "x") }
            await waitFor { s.errorText != nil }
            #expect(RemoteRefusalStub.count("GET /books") == 1)
            #expect(s.errorText == reason)
        }
    }

    /// 応答と、そのとき出る文（施錠は解錠のフォームになる）。
    private nonisolated static let failures = ["failure", "forbidden", "limited", "locked", "cancelled"]
    private func failure(_ kind: String, fallback: String) -> (RemoteRefusalStub.Reply, String?) {
        switch kind {
        case "forbidden": (.init(status: 403), String(localized: "編集権限がありません"))
        case "limited": (refused(400, .valueTooLong), reason)
        case "locked": (lockedReply, RemoteLibraryState.message(for: .libraryLocked))
        case "cancelled": (.init(failure: .cancelled), nil)
        default: (.init(status: 500), fallback)
        }
    }

    @Test("スタンプの適用と消去の失敗: 一覧の取り直しの後も文が残り、一覧と詳細はサーバの値", arguments: failures, [false, true])
    func aFailedStampSaysSo(_ kind: String, _ clear: Bool) async {
        let field = StampField.allCases[0]
        let (reply, text) = failure(kind, fallback: "スタンプの適用に失敗しました")
        let s = makeState(["POST /books/stamp": [reply], "GET /books": [list(1)],
                           "GET /books/1/detail": [.json(detail(id: 1, previous: nil))]])
        s.libraryToken = "KEY"
        s.multiSelection = [1]
        s.selection = 1
        if clear { s.clearStamp(field: field) } else { s.applyStamp(field: field, value: "x") }
        if kind == "locked" {
            await waitFor { s.errorText != nil }
            #expect(isLockedOut(s))
            #expect(RemoteRefusalStub.count("GET /books") == 0)
        } else {
            await waitFor { s.detail != nil }
            await waitFor { s.errorText == text }
            #expect(s.books.map(\.id) == [1])
            #expect(s.detail?.id == 1)
            #expect(s.libraryToken == "KEY")
        }
        #expect(s.errorText == text)
    }

    @Test("スタンプの失敗の後の取り直しで施錠が分かったら、施錠の文を残す")
    func aLockFoundAfterAFailedStampKeepsItsText() async {
        let s = makeState(["POST /books/stamp": [.init(status: 500)], "GET /books": [lockedReply]])
        s.libraryToken = "KEY"
        s.multiSelection = [1]
        s.selection = 1
        s.applyStamp(field: StampField.allCases[0], value: "x")
        await waitFor { RemoteRefusalStub.count("GET /books/1/detail") == 1 }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(isLockedOut(s))
        #expect(s.errorText == RemoteLibraryState.message(for: .libraryLocked))
    }

    private var putStamps: String { "PUT /stamp-definitions" }
    private func definitions(_ values: String...) -> RemoteRefusalStub.Reply {
        .json(StampDefinitionsDTO(definitions: [StampField.allCases[0].dbColumn: values]))
    }
    private func shownDefinitions(_ s: RemoteLibraryState) -> [String]? {
        s.stampDefinitions[StampField.allCases[0].dbColumn]
    }

    @Test("スタンプの定義の保存の失敗: 文を出し、サーバの定義に戻す", arguments: failures, [false, true])
    func aFailedStampDefinitionIsRolledBack(_ kind: String, _ deletes: Bool) async {
        let field = StampField.allCases[0]
        let (reply, text) = failure(kind, fallback: "スタンプの保存に失敗しました")
        let s = makeState([putStamps: [reply], stampRequest: [definitions("a"), definitions("a", "server")]])
        s.libraryToken = "KEY"
        await s.loadStampDefinitions()
        if deletes { s.deleteStampDefinition(field: field, value: "a") } else { s.addStampDefinition(field: field, value: "new") }
        #expect(shownDefinitions(s) == (deletes ? [] : ["a", "new"]))
        // 施錠なら、書庫を見る資格を失ったので空。
        let expected = kind == "locked" ? nil : ["a", "server"]
        await waitFor { shownDefinitions(s) == expected }
        #expect(shownDefinitions(s) == expected)
        #expect(s.errorText == text)
        #expect(isLockedOut(s) == (kind == "locked"))
    }

    @Test("定義の保存も取り直しも失敗したら、保存の前の定義に戻す")
    func anUnreachableServerRestoresTheEarlierDefinitions() async {
        let s = makeState([putStamps: [.init(status: 500)], stampRequest: [definitions("a"), .init(status: 500)]])
        await s.loadStampDefinitions()
        s.addStampDefinition(field: StampField.allCases[0], value: "new")
        await waitFor { shownDefinitions(s) == ["a"] }
        #expect(shownDefinitions(s) == ["a"])
        #expect(s.errorText == "スタンプの保存に失敗しました")
    }

    @Test("定義の保存が重なって両方とも失敗しても、サーバに無い定義を残さない")
    func overlappingFailedSavesLeaveNoPhantomDefinition() async {
        let field = StampField.allCases[0]
        let s = makeState([putStamps: [.init(status: 500)], stampRequest: [definitions("a"), .init(status: 500)]])
        await s.loadStampDefinitions()
        s.addStampDefinition(field: field, value: "b")
        s.addStampDefinition(field: field, value: "c")
        #expect(shownDefinitions(s) == ["a", "b", "c"])
        await waitFor { shownDefinitions(s) == ["a"] }
        #expect(shownDefinitions(s) == ["a"])
        #expect(RemoteRefusalStub.count(putStamps) == 2)
    }

    @Test("定義の保存に失敗し、同時の適用が成功しても、適用の後の取り直しで文が消えない")
    func aDefinitionFailureSurvivesTheStampReload() async {
        let hold = RemoteRefusalStub.Hold()
        let s = makeState([putStamps: [.init(status: 500)], stampRequest: [definitions("a")],
                           "POST /books/stamp": [RemoteRefusalStub.Reply(body: Data(#"{"updated":1}"#.utf8), hold: hold)],
                           "GET /books": [list(1)]])
        await s.loadStampDefinitions()
        s.multiSelection = [1]
        s.addStampDefinition(field: StampField.allCases[0], value: "new")
        await waitFor { s.errorText != nil }
        #expect(s.errorText == "スタンプの保存に失敗しました")
        hold.release()
        await waitFor { !s.books.isEmpty }
        await waitFor { s.errorText != nil }
        #expect(s.books.map(\.id) == [1])
        #expect(s.errorText == "スタンプの保存に失敗しました")
    }

    @Test("定義の保存が 2 つとも成功し、先の応答が後に届いても、後の保存の定義が残る")
    func aLateSaveReplyDoesNotReplaceANewerOne() async {
        let field = StampField.allCases[0], hold = RemoteRefusalStub.Hold()
        var late = definitions("a", "b")
        late.hold = hold
        let s = makeState([putStamps: [late, definitions("a", "b", "c")], stampRequest: [definitions("a")]])
        await s.loadStampDefinitions()
        s.addStampDefinition(field: field, value: "b")
        for await _ in hold.arrived { break }
        s.addStampDefinition(field: field, value: "c")
        await waitFor { s.stampSavesInFlight == 1 }
        hold.release()
        await waitFor { s.stampSavesInFlight == 0 }
        #expect(s.stampSavesInFlight == 0)
        #expect(shownDefinitions(s) == ["a", "b", "c"])
    }

    @Test("失敗した保存の取り直しが、次の保存の成功より後に届いても、次の保存の定義が残る")
    func aLateRereadDoesNotReplaceANewerSave() async {
        let field = StampField.allCases[0], hold = RemoteRefusalStub.Hold()
        var late = definitions("a")
        late.hold = hold
        let s = makeState([putStamps: [.init(status: 500), definitions("a", "b", "c")],
                           stampRequest: [definitions("a"), late]])
        await s.loadStampDefinitions()
        s.addStampDefinition(field: field, value: "b")
        for await _ in hold.arrived { break }
        s.addStampDefinition(field: field, value: "c")
        await waitFor { s.stampSavesInFlight == 1 }
        hold.release()
        await waitFor { s.stampSavesInFlight == 0 }
        #expect(s.stampSavesInFlight == 0)
        #expect(shownDefinitions(s) == ["a", "b", "c"])
    }

    @Test("保存の間に取れた新しい定義は、保存も取り直しも失敗した後に残り、保存中の追加を画面から消さない")
    func definitionsLoadedDuringAFailedSaveAreKept() async {
        let hold = RemoteRefusalStub.Hold()
        let s = makeState([putStamps: [.init(status: 500, hold: hold)],
                           stampRequest: [definitions("a"), definitions("a", "other"), .init(status: 500)]])
        await s.loadStampDefinitions()
        s.addStampDefinition(field: StampField.allCases[0], value: "b")
        for await _ in hold.arrived { break }
        await s.loadStampDefinitions()
        #expect(shownDefinitions(s) == ["a", "b"])
        hold.release()
        await waitFor { s.stampSavesInFlight == 0 }
        #expect(s.stampSavesInFlight == 0)
        #expect(shownDefinitions(s) == ["a", "other"])
    }

    @Test("保存の前に始めた取得が、保存の成功より後に届いても、保存した定義が残る")
    func aLateLoadDoesNotReplaceASavedDefinition() async {
        let hold = RemoteRefusalStub.Hold()
        var late = definitions("a")
        late.hold = hold
        let s = makeState([putStamps: [definitions("a", "b")], stampRequest: [definitions("a"), late]])
        await s.loadStampDefinitions()
        let loading = Task { await s.loadStampDefinitions() }
        for await _ in hold.arrived { break }
        s.addStampDefinition(field: StampField.allCases[0], value: "b")
        await waitFor { s.stampSavesInFlight == 0 }
        hold.release()
        await loading.value
        #expect(shownDefinitions(s) == ["a", "b"])
    }

    @Test("定義の取り直しで施錠が分かったら、解錠の画面にして定義を空にする")
    func aLockFoundByTheStampRereadShowsTheUnlockForm() async {
        let s = makeState([putStamps: [.init(status: 500)], stampRequest: [definitions("a"), lockedReply]])
        s.libraryToken = "KEY"
        await s.loadStampDefinitions()
        s.addStampDefinition(field: StampField.allCases[0], value: "b")
        await waitFor { s.stampSavesInFlight == 0 }
        #expect(isLockedOut(s))
        #expect(s.errorText == RemoteLibraryState.message(for: .libraryLocked))
        #expect(s.stampDefinitions == [:])
    }

    private let stampsNotLoaded = "スタンプの一覧を読み込めていないため、保存できませんでした"
    private func sentDefinitions() -> [String]? {
        RemoteRefusalStub.lastBody(putStamps)
            .flatMap { try? JSONDecoder().decode(StampDefinitionsDTO.self, from: $0) }?
            .definitions[StampField.allCases[0].dbColumn]
    }

    @Test("定義の取り直しが一時の失敗なら、前の定義を残し、そのまま足せる", arguments: [
        RemoteRefusalStub.Reply(status: 500), .init(failure: .notConnectedToInternet), .init(failure: .cancelled),
        .init(body: Data("?".utf8)),
    ])
    func aFailedStampLoadKeepsTheDefinitions(_ reply: RemoteRefusalStub.Reply) async {
        let s = makeState([putStamps: [definitions("a", "b")], stampRequest: [definitions("a"), reply]])
        await s.loadStampDefinitions()
        await s.loadStampDefinitions()
        #expect(shownDefinitions(s) == ["a"])
        s.addStampDefinition(field: StampField.allCases[0], value: "b")
        await waitFor { RemoteRefusalStub.count(putStamps) == 1 && s.stampSavesInFlight == 0 }
        #expect(sentDefinitions() == ["a", "b"])
        #expect(RemoteRefusalStub.count(stampRequest) == 2)
    }

    @Test("定義の取り直しで書庫を見る資格を失ったと分かったら、定義を空にする", arguments: lostAccessReplies)
    func losingAccessClearsTheDefinitions(_ reply: RemoteRefusalStub.Reply) async {
        let s = makeState([stampRequest: [definitions("a"), reply]])
        await s.loadStampDefinitions()
        await s.loadStampDefinitions()
        #expect(s.stampDefinitions == [:])
    }

    @Test("施錠をほかの要求で知ったら定義を空にし、施錠の前に出した取得の答えも入れない")
    func aLockSeenElsewhereClearsTheDefinitions() async {
        let hold = RemoteRefusalStub.Hold()
        var late = definitions("a")
        late.hold = hold
        let s = makeState([stampRequest: [definitions("a"), late]])
        await s.loadStampDefinitions()
        let loading = Task { await s.loadStampDefinitions() }
        for await _ in hold.arrived { break }
        s.invalidateLibraryToken()
        #expect(s.stampDefinitions == [:])
        hold.release()
        await loading.value
        #expect(s.stampDefinitions == [:])
    }

    @Test("保存の間に資格を失ったら、保存がどう終わっても、前の定義を画面に戻さない",
          arguments: [200, 500], [false, true])
    func aSaveEndingAfterLosingAccessRestoresNothing(_ status: Int, _ seenElsewhere: Bool) async {
        let hold = RemoteRefusalStub.Hold()
        var put = status == 200 ? definitions("a", "b") : .init(status: status)
        put.hold = hold
        let lost: [RemoteRefusalStub.Reply] = seenElsewhere ? [] : [.init(status: 401)]
        let s = makeState([putStamps: [put], stampRequest: [definitions("a")] + lost + [.init(status: 500)]])
        await s.loadStampDefinitions()
        s.addStampDefinition(field: StampField.allCases[0], value: "b")
        for await _ in hold.arrived { break }
        if seenElsewhere { s.invalidateLibraryToken() } else { await s.loadStampDefinitions() }
        #expect(s.stampDefinitions == [:])
        hold.release()
        // 保存が成功していれば 1 回だけ取り直す（解錠の画面の間は取り直さない）。
        let expected = 1 + lost.count + (status == 200 && !seenElsewhere ? 1 : 0)
        await waitFor { RemoteRefusalStub.count(stampRequest) == expected }
        // 取り直しの出ない場合も保存の終わりを見られるよう、後から出した要求が返るまで待つ（失敗なので何も変えない）。
        await s.loadStampDefinitions()
        #expect(RemoteRefusalStub.count(stampRequest) == expected + 1)
        #expect(s.stampDefinitions == [:])
        #expect(s.stampSavesInFlight == 0)
    }

    @Test("資格を失う前に出した保存が後から成功したら、定義を取り直してから次の変更を保存する")
    func aSaveSucceedingAfterLosingAccessIsReadAgain() async {
        let field = StampField.allCases[0]
        let putHold = RemoteRefusalStub.Hold(), rereadHold = RemoteRefusalStub.Hold()
        var put = definitions("a", "b"), reread = definitions("a", "b")
        put.hold = putHold
        reread.hold = rereadHold
        let s = makeState([
            putStamps: [put, definitions("a", "b", "c")],
            stampRequest: [definitions("a"), .init(status: 401), definitions("a"), reread, definitions("a", "b")],
        ])
        await s.loadStampDefinitions()
        s.addStampDefinition(field: field, value: "b")
        for await _ in putHold.arrived { break }
        await s.loadStampDefinitions()
        #expect(s.stampDefinitions == [:])
        // 保存がサーバに届く前の定義を取った。
        await s.loadStampDefinitions()
        #expect(shownDefinitions(s) == ["a"])
        putHold.release()
        await waitFor { RemoteRefusalStub.count(stampRequest) == 4 }
        #expect(RemoteRefusalStub.count(stampRequest) == 4)
        // 取り直しの間の追加も、前の保存を消さない。
        s.addStampDefinition(field: field, value: "c")
        await waitFor { RemoteRefusalStub.count(putStamps) == 2 && s.stampSavesInFlight == 0 }
        #expect(sentDefinitions() == ["a", "b", "c"])
        rereadHold.release()
        #expect(shownDefinitions(s) == ["a", "b", "c"])
    }

    /// 定義が取れていない窓。`cleared` なら、一度取れた後に資格を失って空になった窓。
    private func stateWithoutDefinitions(cleared: Bool, then reply: RemoteRefusalStub.Reply,
                                         put: RemoteRefusalStub.Reply = .init(status: 500)) async -> RemoteLibraryState {
        let first: [RemoteRefusalStub.Reply] = cleared ? [definitions("a"), .init(status: 401)] : [.init(status: 500)]
        let s = makeState([putStamps: [put], stampRequest: first + [reply]])
        for _ in first { await s.loadStampDefinitions() }
        #expect(s.stampDefinitions == [:])
        RemoteRefusalStub.reset([putStamps: [put], stampRequest: [reply]])
        return s
    }

    @Test("定義が取れていなければ 1 回だけ取り直し、それも失敗なら保存せずに文を出す", arguments: [false, true], [false, true])
    func stampsAreNotSavedBeforeTheyWereLoaded(_ cleared: Bool, _ deletes: Bool) async {
        let field = StampField.allCases[0]
        let s = await stateWithoutDefinitions(cleared: cleared, then: .init(status: 500))
        if deletes { s.deleteStampDefinition(field: field, value: "a") } else { s.addStampDefinition(field: field, value: "b") }
        await waitFor { s.errorText != nil }
        #expect(s.errorText == stampsNotLoaded)
        #expect(s.stampDefinitions == [:])
        #expect(RemoteRefusalStub.count(stampRequest) == 1)
        #expect(RemoteRefusalStub.count(putStamps) == 0)
    }

    @Test("定義が取れていないときの取り直しが成功したら、取れた定義に足し引きして保存する", arguments: [false, true], [false, true])
    func stampsAreSavedAfterALateLoad(_ cleared: Bool, _ deletes: Bool) async {
        let field = StampField.allCases[0], expected = deletes ? ["b"] : ["a", "b", "c"]
        let s = await stateWithoutDefinitions(cleared: cleared, then: definitions("a", "b"),
                                              put: .json(StampDefinitionsDTO(definitions: [field.dbColumn: expected])))
        if deletes { s.deleteStampDefinition(field: field, value: "a") } else { s.addStampDefinition(field: field, value: "c") }
        await waitFor { shownDefinitions(s) == expected && s.stampSavesInFlight == 0 }
        #expect(shownDefinitions(s) == expected)
        #expect(sentDefinitions() == expected)
        #expect(RemoteRefusalStub.count(stampRequest) == 1)
        #expect(s.errorText == nil)
    }

    @Test("取り直しの間に続けて足しても、取り直しは 1 回で、まとめて 1 回で保存し、どれも失わない")
    func definitionsAddedDuringTheLateLoadAreAllSaved() async {
        let field = StampField.allCases[0], hold = RemoteRefusalStub.Hold()
        var late = definitions("a")
        late.hold = hold
        let s = makeState([putStamps: [definitions("a", "b", "c")], stampRequest: [late]])
        s.addStampDefinition(field: field, value: "b")
        await waitFor { RemoteRefusalStub.count(stampRequest) == 1 }
        s.addStampDefinition(field: field, value: "c")
        #expect(RemoteRefusalStub.count(putStamps) == 0)
        hold.release()
        await waitFor { RemoteRefusalStub.count(putStamps) > 0 && s.stampSavesInFlight == 0 }
        #expect(sentDefinitions() == ["a", "b", "c"])
        #expect(shownDefinitions(s) == ["a", "b", "c"])
        #expect(RemoteRefusalStub.count(stampRequest) == 1)
        #expect(RemoteRefusalStub.count(putStamps) == 1)
    }

    @Test("定義が取れていないときの取り直しで施錠が分かったら、文ではなく解錠の画面")
    func aLockFoundByTheLateLoadShowsTheUnlockForm() async {
        let s = makeState([stampRequest: [lockedReply]])
        s.libraryToken = "KEY"
        s.addStampDefinition(field: StampField.allCases[0], value: "b")
        await waitFor { s.errorText != nil }
        #expect(isLockedOut(s))
        #expect(s.errorText == RemoteLibraryState.message(for: .libraryLocked))
        #expect(RemoteRefusalStub.count(putStamps) == 0)
    }

    @Test("定義を取れず保存できなくても、選んだ本への適用は送り、その取り直しの後も文が残る")
    func theStampIsAppliedEvenIfTheDefinitionsDoNotLoad() async {
        let hold = RemoteRefusalStub.Hold()
        let s = makeState([stampRequest: [.init(status: 500)],
                           "POST /books/stamp": [RemoteRefusalStub.Reply(body: Data(#"{"updated":1}"#.utf8), hold: hold)],
                           "GET /books": [list(1)]])
        s.multiSelection = [1]
        s.addStampDefinition(field: StampField.allCases[0], value: "b")
        await waitFor { s.errorText != nil }
        #expect(s.errorText == stampsNotLoaded)
        hold.release()
        await waitFor { !s.books.isEmpty }
        await waitFor { s.errorText != nil }
        #expect(s.books.map(\.id) == [1])
        #expect(s.errorText == stampsNotLoaded)
        #expect(RemoteRefusalStub.count("POST /books/stamp") == 1)
        #expect(RemoteRefusalStub.count(putStamps) == 0)
    }

    @Test("定義が 1 つも無い書庫では、取り直さずに足せる")
    func theFirstDefinitionCanBeAdded() async {
        let s = makeState([putStamps: [definitions("a")], stampRequest: [.json(StampDefinitionsDTO(definitions: [:]))]])
        await s.loadStampDefinitions()
        s.addStampDefinition(field: StampField.allCases[0], value: "a")
        #expect(shownDefinitions(s) == ["a"])
        await waitFor { RemoteRefusalStub.count(putStamps) == 1 && s.stampSavesInFlight == 0 }
        #expect(sentDefinitions() == ["a"])
        #expect(shownDefinitions(s) == ["a"])
        #expect(RemoteRefusalStub.count(stampRequest) == 1)
    }

    // MARK: 読んだ日

    private func unreadBook(_ filename: String) -> BookListItemDTO {
        BookListItemDTO(id: 1, title: "本", author: nil, series: nil, volume: nil, rating: 0, unseen: true,
                        bookType: 0, pages: nil, lastPage: nil, lastReadAt: nil,
                        dateAdded: Date(timeIntervalSince1970: 0), hasCover: false, coverVersion: nil, filename: filename)
    }

    @Test("開けなかった本は、未読も読んだ日も変えない", arguments: ["locked", "busy", "failure", "empty", "epub"])
    func aRefusedOpenKeepsTheReadDate(_ kind: String) async {
        let reply = switch kind {
        case "locked": lockedReply
        case "busy": busy("7")
        case "empty": emptyBook
        case "epub": RemoteRefusalStub.Reply.json(ManifestDTO(pageCount: 1, direction: "rtl", format: "epub", etag: "e"))
        default: RemoteRefusalStub.Reply(status: 500)
        }
        let (s, _, _) = openState([reply])
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("refused-open-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        s.remoteEPUBCache = RemoteEPUBCache(baseDirectory: base)
        s.viewerSettings = ViewerSettings(defaults: prefs.defaults)
        s.viewerSettings.useBuiltInImageViewer = true
        var recorded = 0
        s.viewerHandoff.recordLastRead = { _ in recorded += 1 }
        let book = unreadBook(kind == "epub" ? "a.epub" : "a.zip")
        s.books = [book]
        s.openViewer(book: book)
        await waitFor { s.errorText != nil }
        #expect(s.errorText != nil)
        #expect(recorded == 1)
        #expect(s.books.first?.unseen == true)
        #expect(s.books.first?.lastReadAt == nil)
    }

    @Test("画像の本は、ページ数が分かった後に取り消されて窓が開かなければ、未読も読んだ日も変えない")
    func aCancelledOpenKeepsTheReadDate() async {
        let hold = RemoteRefusalStub.Hold()
        let s = makeState(["GET /manifest": [.json(ManifestDTO(pageCount: 3, direction: "rtl", format: "archive", etag: "e"))],
                           "GET /detail": [.init(status: 500, hold: hold)]])
        var opened = 0
        s.viewerWindowOverride = { _ in opened += 1 }
        let book = unreadBook("a.zip")
        s.books = [book]
        let opening = Task { await openBuiltIn(s, book) }
        for await _ in hold.arrived { break }
        opening.cancel()
        await opening.value
        hold.release()
        #expect(opened == 0)
        #expect(s.books.first?.unseen == true)
        #expect(s.books.first?.lastReadAt == nil)
        #expect(s.errorText == nil)
    }

    @Test("開けた本は既読になり、読んだ日が入る", arguments: ["image", "downloaded", "epub"])
    func anOpenedBookIsMarkedRead(_ kind: String) async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("opened-book-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        var replies = ["GET /manifest": [RemoteRefusalStub.Reply.json(ManifestDTO(
            pageCount: 3, direction: "rtl", format: kind == "epub" ? "epub" : "archive", etag: "e"))]]
        if kind == "epub" {
            let file = try RemoteOpenCancellationTests.makeMinimalEPUB(in: base)
            replies["GET /file"] = [RemoteRefusalStub.Reply(body: try Data(contentsOf: file))]
        }
        let s = makeState(replies)
        s.remoteEPUBCache = RemoteEPUBCache(baseDirectory: base.appendingPathComponent("cache"))
        var opened: [String] = []
        s.viewerWindowOverride = { prepared in
            opened.append(prepared == nil ? "image" : "epub")
            prepared?.reader.tearDown()
        }
        let book = unreadBook(kind == "epub" ? "a.epub" : "a.zip")
        s.books = [book]
        s.detail = BookDetailDTO(
            id: book.id, title: "本", author: nil, genre: nil, path: nil, dateAdded: book.dateAdded, playDate: nil,
            bookType: 0, fileType: 0, pages: nil, rating: 0, unseen: true, keywordA: nil, keywordB: nil, keywordC: nil,
            neta: nil, memo: nil, series: nil, volume: nil, coverImageName: nil, coverCropRectJSON: nil, pageDirection: nil)
        let identity = ViewerIdentity.remote(serverID: s.serverID.uuidString, libraryUUID: s.libraryUUID, bookID: book.id)
        #expect(ViewerWindowRegistry.shared.beginOpen(identity))
        defer { ViewerWindowRegistry.shared.cancelOpen(identity) }
        let offline: (row: BookRow, content: BookContent)? = kind == "downloaded"
            ? (.g51Fixture(id: book.id, title: "本"), G74FakeContent(step: .succeed)) : nil
        await s.runBuiltInOpen(book: book, identity: identity, resumeDirect: true, handedManifest: nil,
                               downloaded: nil, offline: offline)
        #expect(s.books.first?.unseen == false)
        #expect(s.books.first?.lastReadAt != nil)
        // 詳細に出ている本なら、詳細の「最後に読んだ日」と既読も一覧とそろう。
        #expect(s.detail?.unseen == false)
        #expect(s.detail?.playDate == s.books.first?.lastReadAt)
        #expect(s.errorText == nil)
        #expect(opened == [kind == "epub" ? "epub" : "image"])
    }

    @Test("詳細を取りに行っている間に開いた本でも、詳細の読んだ日が古い値に戻らない")
    func openingWhileTheDetailsLoadKeepsTheReadDate() async throws {
        let hold = RemoteRefusalStub.Hold()
        let old = BookDetailDTO(
            id: 1, title: "本", author: nil, genre: nil, path: nil, dateAdded: Date(timeIntervalSince1970: 0),
            playDate: Date(timeIntervalSince1970: 100), bookType: 0, fileType: 0, pages: nil, rating: 0, unseen: true,
            keywordA: nil, keywordB: nil, keywordC: nil, neta: nil, memo: nil, series: nil, volume: nil,
            coverImageName: nil, coverCropRectJSON: nil, pageDirection: nil)
        let s = makeState(["GET /detail": [RemoteRefusalStub.Reply(body: RemoteRefusalStub.Reply.json(old).body, hold: hold)]])
        s.viewerWindowOverride = { _ in }
        let book = unreadBook("a.zip")
        s.books = [book]
        let selecting = Task { await s.selectBook(book.id) }
        for await _ in hold.arrived { break }
        let identity = ViewerIdentity.remote(serverID: s.serverID.uuidString, libraryUUID: s.libraryUUID, bookID: book.id)
        #expect(ViewerWindowRegistry.shared.beginOpen(identity))
        defer { ViewerWindowRegistry.shared.cancelOpen(identity) }
        await s.runBuiltInOpen(book: book, identity: identity, resumeDirect: true, handedManifest: nil,
                               downloaded: nil, offline: (.g51Fixture(id: book.id, title: "本"), G74FakeContent(step: .succeed)))
        hold.release()
        await selecting.value
        let shown = try #require(s.detail)
        #expect(shown.unseen == false)
        #expect(shown.playDate == s.books.first?.lastReadAt)
    }

    @Test("棚への追加・除外")
    func shelfChangesShowTheReason() async {
        let s = makeState(["POST /shelves/9/books": [refused(503, .busy)], "DELETE /shelves/9/books": [refused(503, .busy)]])
        await s.addSelectionToShelf(9, ids: [1])
        #expect(s.errorText == reason)
        s.errorText = nil
        await s.removeSelectionFromShelf(9, ids: [1])
        #expect(s.errorText == reason)
    }

    @Test("重複の走査: すでに進んでいればサーバの文、ほかの失敗は今までの文")
    func duplicateScanShowsTheReason() async {
        let s = makeState(["POST /duplicates/scan": [refused(409, .scanInProgress), .init(status: 500)]])
        #expect(await s.scanDuplicatesNow() == nil)
        #expect(s.errorText == reason)
        #expect(await s.scanDuplicatesNow() == nil)
        #expect(s.errorText == String(localized: "重複スキャンに失敗しました"))
    }

    // MARK: 表紙

    @Test("表紙: 画素数の 413 はサーバの文、code の無い 413 は 30MB の文")
    func coverShowsTheReason() async {
        let image = Data("image bytes".utf8)
        let s = makeState(["PUT /books/1/cover-image": [refused(413, .imageTooLarge), .init(status: 413)]])
        await s.setRemoteExternalCover(bookID: 1, imageData: image, cropJSON: nil)
        #expect(s.errorText == reason)
        await s.setRemoteExternalCover(bookID: 1, imageData: image, cropJSON: nil)
        #expect(s.errorText == String(localized: "画像が大きすぎます（30MB まで）"))
        #expect(RemoteRefusalStub.lastBody("PUT /books/1/cover-image") == image)
    }

    /// 「表紙を編集」で画像を選んだときと同じ順に送る（`RemoteLibraryView` のつなぎ方と同じ）。
    private func pickCover(_ s: RemoteLibraryState, cropRect: CGRect?) async -> [AppError] {
        var crops: [Task<Void, Never>] = []
        var shown: [AppError] = []
        await DetailPaneView.applyPickedCover(
            entry: "p2.jpg", cropRect: cropRect, bookID: 1,
            setCover: { name, id in
                try await s.setRemoteCover(bookID: id, coverImageName: name, setName: true, cropJSON: nil, setCrop: false)
            },
            setCrop: { id, json in
                crops.append(Task {
                    try? await s.setRemoteCover(bookID: id, coverImageName: nil, setName: false, cropJSON: json, setCrop: true)
                })
            },
            clearCrop: { id in
                crops.append(Task {
                    try? await s.setRemoteCover(bookID: id, coverImageName: nil, setName: false, cropJSON: nil, setCrop: true)
                })
            },
            onError: { shown.append($0) })
        for crop in crops { await crop.value }
        return shown
    }

    @Test("表紙の画像を選んで失敗したら、理由を 1 回だけ出し、切り抜きは送らない",
          arguments: ["400", "400 empty", "403", "500", "offline"], [false, true])
    func aFailedCoverChangeKeepsTheCrop(_ kind: String, _ cropped: Bool) async {
        let fallback = String(localized: "表紙の更新に失敗しました")
        let (reply, text): (RemoteRefusalStub.Reply, String) = switch kind {
        case "400": (.refused(400, code: nil, message: reason), reason)
        case "400 empty": (.refused(400, code: nil, message: ""), fallback)
        case "403": (.init(status: 403), String(localized: "編集権限がありません"))
        case "offline": (.init(failure: .notConnectedToInternet), fallback)
        default: (.init(status: 500), fallback)
        }
        let s = makeState(["PUT /books/1/cover": [reply]])
        let shown = await pickCover(s, cropRect: cropped ? CGRect(x: 0, y: 0, width: 0.5, height: 1) : nil)
        #expect(s.errorText == text)
        #expect(shown.isEmpty)
        #expect(RemoteRefusalStub.count("PUT /books/1/cover") == 1)
    }

    @Test("表紙の画像を選んで成功したら、続けて切り抜きを送る（切り抜かなければ消す）", arguments: [false, true])
    func aCoverChangeSendsTheCrop(_ cropped: Bool) async throws {
        let s = makeState(["PUT /books/1/cover": [.json(detail(id: 1, previous: nil))]])
        let rect = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        #expect(await pickCover(s, cropRect: cropped ? rect : nil).isEmpty)
        #expect(s.errorText == nil)
        #expect(RemoteRefusalStub.count("PUT /books/1/cover") == 2)
        let body = try #require(RemoteRefusalStub.lastBody("PUT /books/1/cover"))
        let sent = try JSONDecoder().decode(CoverUpdateRequest.self, from: body)
        #expect(!sent.setCoverImageName && sent.setCoverCropRect)
        #expect(sent.coverCropRect == (cropped ? BookRow.encodeCoverCropRect(rect) : nil))
    }

    /// 送った中身だけを見る。成功させると共有の表紙キャッシュに触るので、応答は失敗にしておく。
    @Test("表紙に PDF を渡すと、1 ページ目の画像を送る")
    func pdfCoverIsSentAsAnImage() async throws {
        let s = makeState(["PUT /books/1/cover-image": [.init(status: 500)]])
        let pdf = SamplePDF.make()
        await s.setRemoteExternalCover(bookID: 1, imageData: pdf, cropJSON: nil)
        let sent = try #require(RemoteRefusalStub.lastBody("PUT /books/1/cover-image"))
        #expect(sent != pdf)
        #expect(CoverJPEG.pixelCount(of: sent) != nil)
    }

    @Test("描けない PDF は送らず、今までの失敗の文を出す")
    func undrawablePDFCoverIsNotSent() async {
        let s = makeState([:])
        await s.setRemoteExternalCover(bookID: 1, imageData: SamplePDF.locked(), cropJSON: nil)
        #expect(RemoteRefusalStub.count("PUT /books/1/cover-image") == 0)
        #expect(s.errorText == String(localized: "表紙の更新に失敗しました"))
    }

    // MARK: 列（ブラウザ区画）

    /// 差し込む待ち。頼まれた秒数を覚え、実時間では待たない。
    private final class Waits: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [TimeInterval] = []
        var seconds: [TimeInterval] { lock.withLock { stored } }
        func add(_ s: TimeInterval) { lock.withLock { stored.append(s) } }
    }

    private func facetState(_ replies: [RemoteRefusalStub.Reply]) -> (RemoteLibraryState, Waits) {
        let s = makeState(["GET /facets/author": replies])
        let waits = Waits()
        s.busyRetrySleep = { waits.add($0) }
        return (s, waits)
    }

    private func busy(_ retryAfter: String?) -> RemoteRefusalStub.Reply {
        .refused(503, code: "busy", message: reason, retryAfter: retryAfter)
    }

    @Test("列は混雑のとき、伝えられた秒数の後に 1 回だけ取り直す")
    func facetsRetryOnceWhenBusy() async {
        let (s, waits) = facetState([busy("7"), .json(["a", "b"])])
        #expect(await s.facetValues("author", []) == ["a", "b"])
        #expect(waits.seconds == [7])
        #expect(RemoteRefusalStub.count("GET /facets/author") == 2)
        #expect(s.errorText == nil)
    }

    @Test("伝えられた秒数が大きくても、待つのは 10 秒まで（列と棚）", arguments: ["10", "11", "3600"])
    func busyWaitIsBounded(_ retryAfter: String) async {
        let (facets, facetWaits) = facetState([busy(retryAfter), .json(["a"])])
        #expect(await facets.facetValues("author", []) == ["a"])
        #expect(facetWaits.seconds == [10])
        let (shelves, shelfWaits) = shelfState([busy(retryAfter), .json([favorites])])
        await shelves.loadShelves()
        #expect(shelves.shelves.map(\.id) == [1])
        #expect(shelfWaits.seconds == [10])
    }

    @Test("見出しが無ければ既定の秒数")
    func facetsUseTheDefaultWait() async {
        let (s, waits) = facetState([busy(nil), .json(["a"])])
        #expect(await s.facetValues("author", []) == ["a"])
        #expect(waits.seconds == [TimeInterval(RequestLimitCode.defaultRetryAfterSeconds)])
    }

    @Test("2 回とも混雑なら空で、3 回目は出さない")
    func facetsGiveUpAfterTheSecondBusy() async {
        let (s, waits) = facetState([busy("7")])
        #expect(await s.facetValues("author", []) == [])
        #expect(waits.seconds == [7])
        #expect(RemoteRefusalStub.count("GET /facets/author") == 2)
    }

    @Test("混雑のほかの失敗では取り直さない")
    func facetsDoNotRetryOtherFailures() async {
        for reply in [refused(400, .tooManyValues), .init(status: 503)] {
            let (s, waits) = facetState([reply])
            #expect(await s.facetValues("author", []) == [])
            #expect(waits.seconds.isEmpty)
            #expect(RemoteRefusalStub.count("GET /facets/author") == 1)
        }
    }

    @Test("待つ間に取り消されたら取り直さない（待ちが投げても、投げずに戻っても）", arguments: [true, false])
    func facetsDoNotRetryAfterCancellation(_ sleepThrows: Bool) async {
        let (s, _) = facetState([busy("7"), .json(["a"])])
        s.busyRetrySleep = { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            if sleepThrows { throw CancellationError() }
        }
        let values = await Task { await s.facetValues("author", []) }.value
        #expect(values == [])
        #expect(RemoteRefusalStub.count("GET /facets/author") == 1)
    }

    // MARK: 別の場所での施錠と、その解除

    /// 解錠の画面が出ている窓。`libraries` は書庫の一覧の応答（この書庫の施錠の有無、または失敗）。
    private func lockedOutState(_ libraries: (RemoteLibraryState) -> [RemoteRefusalStub.Reply],
                                unlock: RemoteRefusalStub.Reply = .init(status: 403)) -> RemoteLibraryState {
        let s = makeState([:])
        s.locked = true
        s.errorText = RemoteLibraryState.lockedWithoutKeyMessage
        RemoteRefusalStub.reset(["GET /libraries": libraries(s), "POST /unlock": [unlock]])
        return s
    }
    private func library(_ s: RemoteLibraryState, locked: Bool) -> RemoteRefusalStub.Reply {
        .json([LibraryDTO(id: s.libraryUUID, name: "テスト", locked: locked, bookCount: 0)])
    }

    @Test("解錠の画面の間に施錠が外れたら、一覧へ戻る（施錠が続く間は待つ）")
    func unlockedElsewhereReturnsToTheList() async {
        let s = lockedOutState { [library($0, locked: true), library($0, locked: false)] }
        await s.watchForUnlock(every: .milliseconds(5))
        #expect(s.locked == false)
        #expect(s.errorText == nil)
        #expect(RemoteRefusalStub.count("GET /libraries") == 2)
        // 一覧・棚は、出てくる一覧の側が自分で取る。
        #expect(RemoteRefusalStub.count("GET /books") == 0)
        #expect(RemoteRefusalStub.count("GET /shelves") == 0)
    }

    @Test("施錠が続く・取れない・一覧に書庫が無い間は、解錠の画面と文を変えない",
          arguments: ["locked", "500", "offline", "missing"])
    func anUnreachableServerKeepsTheUnlockForm(_ kind: String) async {
        let s = lockedOutState { s in
            switch kind {
            case "locked": [library(s, locked: true)]
            case "500": [.init(status: 500)]
            case "offline": [.init(failure: .notConnectedToInternet)]
            default: [.json([LibraryDTO]())]
            }
        }
        let shown = String(localized: "パスワードが違います")
        s.errorText = shown
        let watch = Task { await s.watchForUnlock(every: .milliseconds(5)) }
        await waitFor { RemoteRefusalStub.count("GET /libraries") >= 3 }
        #expect(RemoteRefusalStub.count("GET /libraries") >= 3)
        watch.cancel()
        await watch.value   // 取り消しで終わる
        #expect(s.locked)
        #expect(s.errorText == shown)
    }

    @Test("解錠できた後に遅れて届いた「施錠なし」では、鍵も画面も変えない")
    func aLateAnswerAfterUnlockingChangesNothing() async {
        let hold = RemoteRefusalStub.Hold()
        let s = lockedOutState { s in
            var reply = library(s, locked: false)
            reply.hold = hold
            return [reply]
        }
        let watch = Task { await s.watchForUnlock(every: .milliseconds(5)) }
        await waitFor { RemoteRefusalStub.count("GET /libraries") == 1 }
        #expect(RemoteRefusalStub.count("GET /libraries") == 1)
        s.libraryToken = "KEY"
        s.errorText = "別の文"
        hold.release()
        await watch.value
        #expect(s.locked)
        #expect(s.libraryToken == "KEY")
        #expect(s.errorText == "別の文")
    }

    @Test("解錠の失敗の文: パスワード違い・ほかの理由の 403・試行が多すぎる", arguments: [
        (403, ["X-StackNest-Refusal": "password"], "パスワードが違います"),
        (403, [:], "解錠できませんでした。パスワードか、接続先の設定を確かめてください"),
        (429, [:], "パスワードの試行が多すぎます。しばらく待ってからやり直してください。"),
    ] as [(Int, [String: String], String)])
    func aFailedUnlockSaysWhy(_ status: Int, _ headers: [String: String], _ text: String) async {
        let s = lockedOutState({ [library($0, locked: true)] }, unlock: .init(status: status, headers: headers))
        await s.unlock(password: "x")
        #expect(s.errorText == text)
        #expect(isLockedOut(s))
    }

    @Test("解錠を待つ間に施錠が外れて一覧へ戻ったら、解錠の失敗の文を一覧に出さない", arguments: [403, 429, 500])
    func aFailedUnlockAfterReturningToTheListStaysQuiet(_ status: Int) async {
        let hold = RemoteRefusalStub.Hold()
        let s = lockedOutState({ [library($0, locked: false)] }, unlock: .init(status: status, hold: hold))
        let unlock = Task { await s.unlock(password: "x") }
        for await _ in hold.arrived { break }
        await s.watchForUnlock(every: .milliseconds(5))
        #expect(s.locked == false)
        hold.release()
        await unlock.value
        #expect(s.locked == false)
        #expect(s.libraryToken == nil)
        #expect(s.errorText == nil)
    }

    @Test("一覧へ戻った後に解錠が通ったら、鍵のある施錠された書庫として続ける")
    func aLateSuccessfulUnlockKeepsTheKeyAndTheLock() async {
        let hold = RemoteRefusalStub.Hold()
        var reply = RemoteRefusalStub.Reply.json(["libraryToken": "KEY"])
        reply.hold = hold
        let s = lockedOutState({ [library($0, locked: false)] }, unlock: reply)
        let unlock = Task { await s.unlock(password: "x") }
        for await _ in hold.arrived { break }
        await s.watchForUnlock(every: .milliseconds(5))
        hold.release()
        await unlock.value
        #expect(s.libraryToken == "KEY")
        #expect(s.locked)
        #expect(s.errorText == nil)
    }

    @Test("一覧の画面で施錠が外れたと分かったら、施錠の文だけを消す", arguments: ["鍵なし", "鍵あり", "別の文"])
    func onlyTheLockMessageIsCleared(_ kind: String) async {
        let text = switch kind {
        case "鍵なし": RemoteLibraryState.lockedWithoutKeyMessage
        case "鍵あり": RemoteLibraryState.message(for: .libraryLocked)
        default: kind
        }
        let s = makeState([:])
        RemoteRefusalStub.reset(["GET /libraries": [library(s, locked: false)]])
        s.errorText = text
        s.handleLiveEvent(.settingsChanged(library: s.libraryUUID))
        await waitFor { RemoteRefusalStub.count("GET /libraries") == 1 && !s.isLockStateRefreshInFlight }
        #expect(RemoteRefusalStub.count("GET /libraries") == 1)
        #expect(s.errorText == (kind == "別の文" ? text : nil))
    }

    @Test("解錠の画面の間に「施錠なし」の一覧が届いても、一覧へ戻るまでは施錠された書庫として扱う")
    func theLockFlagFollowsTheUnlockForm() async {
        let s = makeState([:])
        s.invalidateLibraryToken()
        RemoteRefusalStub.reset(["GET /libraries": [library(s, locked: false)]])
        s.handleLiveEvent(.settingsChanged(library: s.libraryUUID))
        await waitFor { RemoteRefusalStub.count("GET /libraries") == 1 && !s.isLockStateRefreshInFlight }
        #expect(RemoteRefusalStub.count("GET /libraries") == 1)
        #expect(isLockedOut(s))
        // 施錠された書庫のイベントは数が 0 なので、件数を出さない。
        s.handleLiveEvent(.maintenanceFinished(library: s.libraryUUID, job: "complete-metadata", outcome: "completed", count: 0))
        #expect(s.maintenanceResult == String(localized: "メンテナンスが終わりました"))
    }

    private var stampRequest: String { "GET /stamp-definitions" }
    private func isLockedOut(_ s: RemoteLibraryState) -> Bool { s.locked && s.libraryToken == nil }

    @Test("何もしていない窓でも、施錠の知らせやつなぎ直しで解錠の画面にする", arguments: ["settingsChanged", "connected"])
    func aLockSeenInTheLibraryListShowsTheUnlockForm(_ kind: String) async {
        let s = makeState([:])
        RemoteRefusalStub.reset(["GET /libraries": [library(s, locked: true)]])
        s.handleLiveEvent(kind == "connected" ? .connected : .settingsChanged(library: s.libraryUUID))
        await waitFor { isLockedOut(s) }
        #expect(isLockedOut(s))
        // つなぎ直しは一覧も取り直す（この stub では成功し、届く順によっては文を消す）ので、文は知らせの方だけで見る。
        if kind == "settingsChanged" { #expect(s.errorText == RemoteLibraryState.lockedWithoutKeyMessage) }
    }

    @Test("鍵のある窓では、施錠の知らせが届いても鍵と画面を変えない")
    func aLockSeenInTheLibraryListKeepsTheKey() async {
        let s = makeState([:])
        RemoteRefusalStub.reset(["GET /libraries": [library(s, locked: true)]])
        s.locked = true
        s.libraryToken = "KEY"
        s.handleLiveEvent(.settingsChanged(library: s.libraryUUID))
        await waitFor { RemoteRefusalStub.count("GET /libraries") == 1 && !s.isLockStateRefreshInFlight }
        #expect(RemoteRefusalStub.count("GET /libraries") == 1)
        #expect(s.libraryToken == "KEY")
        #expect(s.locked)
        #expect(s.errorText == nil)
    }

    @Test("鍵のある窓で施錠が外れたら施錠なしになり、その後の施錠の 403 で解錠の画面になる")
    func aRemovedLockIsFollowedByALaterOne() async {
        let s = makeState([:])
        RemoteRefusalStub.reset(["GET /libraries": [library(s, locked: false)]])
        s.locked = true
        s.libraryToken = "KEY"
        s.handleLiveEvent(.settingsChanged(library: s.libraryUUID))
        await waitFor { !s.locked }
        #expect(s.locked == false)
        s.presentRemoteError(.libraryLocked)
        #expect(isLockedOut(s))
        #expect(s.errorText == RemoteLibraryState.message(for: .libraryLocked))
    }

    @Test("この窓で施錠したら鍵を受け取り、間に施錠の知らせと 403 が届いても解錠の画面にしない",
          arguments: ["POST /lock", "POST /unlock"])
    func lockingFromThisWindowKeepsTheList(_ held: String) async {
        let hold = RemoteRefusalStub.Hold()
        let s = makeState([:])
        var replies: [String: [RemoteRefusalStub.Reply]] = [
            "POST /lock": [.init(status: 204)], "POST /unlock": [.json(["libraryToken": "KEY"])],
            "GET /libraries": [library(s, locked: true)],
        ]
        replies[held]![0].hold = hold
        RemoteRefusalStub.reset(replies)
        let setting = Task { await s.setLibraryLock(password: "x") }
        await waitFor { RemoteRefusalStub.count(held) == 1 }
        #expect(RemoteRefusalStub.count(held) == 1)
        s.handleLiveEvent(.settingsChanged(library: s.libraryUUID))
        await waitFor { RemoteRefusalStub.count("GET /libraries") == 1 && !s.isLockStateRefreshInFlight }
        s.presentRemoteError(.libraryLocked)
        #expect(!isLockedOut(s))
        #expect(s.errorText == nil)
        // 知らせの反映（スタンプ・ラベル）は、鍵を受け取るまで待つ。鍵なしで取ると断られ、今の内容が消える。
        try? await Task.sleep(for: .milliseconds(400))
        #expect(RemoteRefusalStub.count(stampRequest) == 0)
        hold.release()
        #expect(await setting.value)
        #expect(s.libraryToken == "KEY")
        #expect(s.locked)
        #expect(s.errorText == nil)
        #expect(s.editSummary == String(localized: "ロックを設定しました"))
        #expect(RemoteRefusalStub.count("GET /books") == 0)
        await waitFor { RemoteRefusalStub.count(stampRequest) == 1 }
        #expect(RemoteRefusalStub.count(stampRequest) == 1)
    }

    @Test("この窓で施錠した後に鍵を取れなければ、施錠は成功のまま解錠の画面にする", arguments: [
        RemoteRefusalStub.Reply(status: 429), .init(status: 403), .init(failure: .notConnectedToInternet),
    ])
    func lockingWithoutGettingAKeyShowsTheUnlockForm(_ reply: RemoteRefusalStub.Reply) async {
        let s = makeState(["POST /lock": [.init(status: 204)], "POST /unlock": [reply]])
        #expect(await s.setLibraryLock(password: "x"))
        #expect(isLockedOut(s))
        #expect(s.errorText == RemoteLibraryState.lockedWithoutKeyMessage)
        #expect(s.editSummary == String(localized: "ロックを設定しました"))
    }

    @Test("施錠の設定に失敗したら鍵を求めない。間に別の場所の施錠が分かっていれば解錠の画面にする", arguments: [false, true])
    func aFailedLockChangeStillFollowsAnotherLock(_ lockedElsewhere: Bool) async {
        let hold = RemoteRefusalStub.Hold()
        let s = makeState(["POST /lock": [.init(status: 409, hold: hold)]])
        let setting = Task { await s.setLibraryLock(password: "x") }
        for await _ in hold.arrived { break }
        if lockedElsewhere { s.presentRemoteError(.libraryLocked) }
        hold.release()
        #expect(await setting.value == false)
        #expect(RemoteRefusalStub.count("POST /unlock") == 0)
        #expect(isLockedOut(s) == lockedElsewhere)
        #expect(s.errorText == (lockedElsewhere ? RemoteLibraryState.lockedWithoutKeyMessage
                                                : String(localized: "ロックの設定に失敗しました")))
    }

    // MARK: サイドバーの棚

    private nonisolated static let lostAccessReplies: [RemoteRefusalStub.Reply] = [
        .init(status: 403, headers: [RemoteClientError.libraryLockedHeader: "1"]),
        .init(status: 401), .init(status: 403), .init(status: 404),
    ]

    private let favorites = ShelfDTO(id: 1, title: "お気に入り", kind: "favorites", isSmart: false)
    private func shelf(_ id: Int64) -> ShelfDTO { ShelfDTO(id: id, title: "棚 \(id)", kind: "playlist", isSmart: false) }

    /// 棚 3 を選び、お気に入りに本 5 がある状態から始める。`replies` はその後の `GET /shelves` の応答。
    private func shelfState(_ replies: [RemoteRefusalStub.Reply]) -> (RemoteLibraryState, Waits) {
        let s = makeState(["GET /shelves": replies])
        s.shelves = [favorites, shelf(3)]
        s.sidebarSelection = .shelf(3)
        s.favoriteBookIDs = [5]
        let waits = Waits()
        s.busyRetrySleep = { waits.add($0) }
        return (s, waits)
    }

    private func expectUnchanged(_ s: RemoteLibraryState) {
        #expect(s.shelves.map(\.id) == [1, 3])
        #expect(s.sidebarSelection == .shelf(3))
        #expect(s.favoriteBookIDs == [5])
        #expect(RemoteRefusalStub.count("GET /books") == 0)
    }

    @Test("棚が 2 回とも混雑なら、棚・選択・お気に入りを残し、一覧を取り直さない")
    func busyShelvesKeepTheSidebar() async {
        let (s, waits) = shelfState([busy("7")])
        await s.loadShelves()
        expectUnchanged(s)
        #expect(waits.seconds == [7])
        #expect(RemoteRefusalStub.count("GET /shelves") == 2)
        #expect(RemoteRefusalStub.count("GET /counts") == 1)
    }

    @Test("棚の 1 回目が混雑で 2 回目が取れたら、新しい棚になる")
    func shelvesRetryOnceWhenBusy() async {
        let (s, waits) = shelfState([busy(nil), .json([favorites, shelf(3), shelf(4)])])
        await s.loadShelves()
        #expect(s.shelves.map(\.id) == [1, 3, 4])
        #expect(s.sidebarSelection == .shelf(3))
        #expect(waits.seconds == [TimeInterval(RequestLimitCode.defaultRetryAfterSeconds)])
    }

    @Test("取れた一覧に選択中の棚が無ければライブラリに戻す")
    func missingShelfReturnsToTheLibrary() async {
        let (s, _) = shelfState([.json([favorites, shelf(4)])])
        await s.loadShelves()
        #expect(s.shelves.map(\.id) == [1, 4])
        #expect(s.sidebarSelection == .library)
        // 一覧の取り直しと、お気に入りの取り直し。
        #expect(RemoteRefusalStub.count("GET /books") == 2)
    }

    @Test("混雑のほかの一時の失敗でも残し、取り直さない")
    func otherShelfFailuresKeepTheSidebar() async {
        let (s, waits) = shelfState([.init(status: 500)])
        await s.loadShelves()
        expectUnchanged(s)
        #expect(waits.seconds.isEmpty)
        #expect(RemoteRefusalStub.count("GET /shelves") == 1)
    }

    @Test("書庫を見る資格を失ったら、棚だけを消し、選択は変えない", arguments: lostAccessReplies)
    func lostAccessClearsTheShelves(_ reply: RemoteRefusalStub.Reply) async {
        let (s, _) = shelfState([reply])
        await s.loadShelves()
        #expect(s.shelves.isEmpty)
        #expect(s.sidebarSelection == .shelf(3))
        #expect(s.favoriteBookIDs.isEmpty)
        #expect(RemoteRefusalStub.count("GET /books") == 0)
    }

    @Test("書庫を見る資格を失った後に保存されるブラウズの状態は、元の棚のまま", arguments: lostAccessReplies)
    func lostAccessDoesNotSaveAnotherSelection(_ reply: RemoteRefusalStub.Reply) async {
        let (s, _) = shelfState([reply])
        await s.loadShelves()
        s.persistBrowseState()
        let saved = RemoteBrowsePreferences(defaults: prefs.defaults)
            .browseState(serverID: s.serverID, libraryUUID: s.libraryUUID)
        #expect(saved?.sidebar == .shelf(3))
    }

    @Test("待つ間に取り消されたら何も変えない", arguments: [true, false])
    func cancelledShelfRetryChangesNothing(_ sleepThrows: Bool) async {
        let (s, _) = shelfState([busy("7"), .json([shelf(4)])])
        s.busyRetrySleep = { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            if sleepThrows { throw CancellationError() }
        }
        await Task { await s.loadShelves() }.value
        expectUnchanged(s)
        #expect(RemoteRefusalStub.count("GET /shelves") == 1)
    }

    @Test("待つ間に新しい取得が棚を入れたら、古い方は取り直さない")
    func newerShelfLoadStopsTheRetry() async {
        let (s, _) = shelfState([busy("7"), .json([favorites, shelf(3), shelf(4)]), .json([shelf(9)])])
        s.busyRetrySleep = { [weak s] _ in await s?.loadShelves() }
        await s.loadShelves()
        #expect(s.shelves.map(\.id) == [1, 3, 4])
        #expect(RemoteRefusalStub.count("GET /shelves") == 2)
    }

    @Test("遅れて届いた古い応答で、新しい棚を上書きしない（成功でも資格の失敗でも）", arguments: [true, false])
    func lateShelfResponseIsDropped(_ succeeds: Bool) async {
        let hold = RemoteRefusalStub.Hold()
        var late = succeeds ? RemoteRefusalStub.Reply.json([shelf(9)]) : .init(status: 404)
        late.hold = hold
        let (s, _) = shelfState([late, .json([favorites, shelf(3), shelf(4)])])
        let older = Task { await s.loadShelves() }
        for await _ in hold.arrived { break }
        await s.loadShelves()
        hold.release()
        await older.value
        #expect(s.shelves.map(\.id) == [1, 3, 4])
        #expect(s.sidebarSelection == .shelf(3))
    }
}
