// SPDX-License-Identifier: MIT
import Foundation
import LibraryServerAPI
import StackNestL10n

// MARK: - Error

enum APIError: Error, CustomStringConvertible {
    case notFound
    case http(status: Int)
    case network(Error)
    case decode(Error)
    /// G76: 400 の本文に正規表現の検索の code があった（message はサーバの文・Accept-Language の言語）。
    case searchQuery(code: String, message: String)
    /// サーバが理由の code を付けて断った（403 の許されていない操作、または上限の応答）。message はサーバの文。
    case refused(code: String, message: String)
    /// URL のパスの 1 区切りに入れられない値（空・`.`・`..`）。要求は出していない。
    case invalidPathSegment

    /// `refused` として読む 403 の code。
    static let refusedCodes: Swift.Set<String> = ["path_operations_disabled", "path_not_acceptable", "trash_not_acceptable"]

    /// 続けて複数の本を扱うとき、ほかの本でも同じ結果になる失敗か（true なら残りを試さずに止める）。
    var stopsBatch: Bool {
        switch self {
        case .network: return true
        case .http(let s): return [401, 403, 429, 503].contains(s)
        case .refused(let code, _): return RequestLimitCode(rawValue: code) != nil || code == "path_operations_disabled"
        case .notFound, .decode, .searchQuery, .invalidPathSegment: return false
        }
    }

    var description: String {
        switch self {
        case .notFound: return L10n.text("HTTP 404: リソースが見つかりません")
        case .http(let s): return L10n.format("HTTP %lld: サーバエラー", s)
        case .network(let e): return L10n.format("ネットワークエラー: %@", e.localizedDescription)
        case .decode(let e): return L10n.format("デコードエラー: %@", e.localizedDescription)
        case .searchQuery(let code, let message): return "\(message) [\(code)]"
        case .refused(let code, let message): return "\(message) [\(code)]"
        case .invalidPathSegment: return L10n.text("エラー: 空の値や「.」「..」は、ここには指定できません。\n")
        }
    }
}

// MARK: - Client

/// URLSession 同期ラッパ（DispatchSemaphore）。CLI は短命なので sync で問題ない。
struct APIClient {
    let endpoint: ResolvedEndpoint

    /// /api/v1 プレフィックスを付与した API ベース URL（末尾スラッシュ無し）
    private var apiBase: String { endpoint.baseURL + "/api/v1" }

    var token: String { endpoint.token }

    /// テスト可能な URL 構築ヘルパ。path は先頭スラッシュあり（例: "/libraries"）。
    func makeURL(_ path: String) -> URL {
        URL(string: apiBase + path)!
    }

    private var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }

    // MARK: - Sync request helpers

    /// リクエストを組み立てる（副作用なし・テスト可能）。実送信は `request(_:...)` が行う。
    func makeRequest(_ url: URL, method: String = "GET",
                      body: Data? = nil, timeout: TimeInterval? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        // G55: サーバのエラー文言語をこちらの言語に合わせる。
        req.setValue(L10nLang.current.rawValue, forHTTPHeaderField: "Accept-Language")
        if !endpoint.libraryToken.isEmpty {
            req.setValue(endpoint.libraryToken, forHTTPHeaderField: "X-Library-Token")
        }
        if let timeout {
            req.timeoutInterval = timeout
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    /// テスト専用の薄い入口。`makeRequest` の結果をそのまま返す。
    func makeRequestForTesting(path: String, method: String = "GET",
                                body: Data? = nil, timeout: TimeInterval? = nil) -> URLRequest {
        makeRequest(makeURL(path), method: method, body: body, timeout: timeout)
    }

    private func request(_ url: URL, method: String = "GET",
                         body: Data? = nil, timeout: TimeInterval? = nil) throws -> Data {
        try send(makeRequest(url, method: method, body: body, timeout: timeout))
    }

    /// 要求に使う session。リダイレクトは辿らず、3xx の応答をそのまま誤りにする。
    /// delegate の列は session の既定（主の列ではない）なので、`send` の semaphore の待ちと詰まらない。
    static let session: URLSession = URLSession(
        configuration: .ephemeral, delegate: RefuseRedirects(), delegateQueue: nil)

    /// リダイレクトを辿らない delegate。
    final class RefuseRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// 組み立て済みのリクエストを送る（`request(_:...)` と、組み立てを試験する命令が使う）。
    private func send(_ req: URLRequest) throws -> Data {
        var result: Result<Data, Error>?
        let sema = DispatchSemaphore(value: 0)
        Self.session.dataTask(with: req) { data, response, error in
            defer { sema.signal() }
            if let error {
                result = .failure(APIError.network(error))
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status < 200 || status >= 300 { result = .failure(Self.apiError(status: status, body: data)); return }
            result = .success(data ?? Data())
        }.resume()
        sema.wait()

        switch result! {
        case .success(let d): return d
        case .failure(let e): throw e
        }
    }

    /// 2xx 以外の応答を `APIError` に写す（副作用なし・テスト可能）。
    /// 400 の本文が `SearchQueryErrorBody` で code が既知なら `.searchQuery`、
    /// 403 の本文の code が `APIError.refusedCodes` のどれか、または上限の応答の code が `RequestLimitCode` に
    /// あれば `.refused`、それ以外は従来どおり。
    static func apiError(status: Int, body: Data?) -> APIError {
        if status == 404 { return .notFound }
        if status == 403, let body,
           let decoded = try? JSONDecoder().decode(SearchQueryErrorBody.self, from: body),
           APIError.refusedCodes.contains(decoded.error.code), !decoded.error.message.isEmpty {
            return .refused(code: decoded.error.code, message: decoded.error.message)
        }
        if RequestLimitCode.statuses.contains(status), let body,
           let decoded = try? JSONDecoder().decode(SearchQueryErrorBody.self, from: body),
           RequestLimitCode(rawValue: decoded.error.code) != nil, !decoded.error.message.isEmpty {
            return .refused(code: decoded.error.code, message: decoded.error.message)
        }
        if status == 400, let body,
           let decoded = try? JSONDecoder().decode(SearchQueryErrorBody.self, from: body),
           SearchQueryErrorBody.codes.contains(decoded.error.code) {
            return .searchQuery(code: decoded.error.code, message: decoded.error.message)
        }
        return .http(status: status)
    }

    /// クエリの値の符号化に使う文字集合（RFC 3986 の unreserved だけ）。
    /// `.urlQueryAllowed` は `&`・`+`・`=`・`#`・`/` を素通しするため、正規表現の検索語が壊れる
    /// （`+` はサーバで空白として読まれうる・`&` と `=` は区切りになる）。
    static let queryValueAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// URL のパスの 1 区切りに入れる値を符号化する（`queryValueAllowed` だけを残す）。
    /// 空・`.`・`..` は誤り（要求を出さない）。
    static func pathSegment(_ value: String) throws -> String {
        guard !value.isEmpty, value != ".", value != ".." else { throw APIError.invalidPathSegment }
        guard let encoded = value.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) else {
            throw APIError.invalidPathSegment
        }
        return encoded
    }

    /// GET /libraries/{uuid}/facets/{field} の URL（副作用なし・テスト可能）。
    func makeFacetsURL(uuid: String, field: String) throws -> URL {
        makeURL("/libraries/\(uuid)/facets/\(try Self.pathSegment(field))")
    }

    /// GET /libraries/{uuid}/integrity/list?status=… の URL（副作用なし・テスト可能）。
    func makeIntegrityListURL(uuid: String, status: String) -> URL {
        let enc = status.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed) ?? status
        return makeURL("/libraries/\(uuid)/integrity/list?status=\(enc)")
    }

    /// /grants/{id} の URL（副作用なし・テスト可能）。
    func makeGrantURL(id: String) throws -> URL {
        makeURL("/grants/\(try Self.pathSegment(id))")
    }

    // MARK: - Public API

    /// GET /api/v1/libraries → JSON Data
    func libraries() throws -> Data {
        try request(makeURL("/libraries"))
    }

    /// GET /api/v1/libraries/:uuid/books → JSON Data（BookPageDTO）
    /// limit はサーバの per（1ページ件数・サーバ側で 1...500 にクランプ）。
    /// filterJSON/browseJSON は URL-encoded JSON としてそのまま渡す（サーバが検証）。
    func listBooks(uuid: String, query: String? = nil, limit: Int? = nil,
                   sort: String? = nil, order: String? = nil,
                   scope: String? = nil, scopeId: Int64? = nil, recentDays: Int? = nil,
                   fields: String? = nil, filterJSON: String? = nil, browseJSON: String? = nil) throws -> Data {
        try request(makeListBooksURL(uuid: uuid, query: query, limit: limit, sort: sort, order: order,
                                     scope: scope, scopeId: scopeId, recentDays: recentDays,
                                     fields: fields, filterJSON: filterJSON, browseJSON: browseJSON))
    }

    /// `listBooks` の URL を組み立てる（副作用なし・テスト可能）。値はすべて `queryValueAllowed` で符号化する。
    func makeListBooksURL(uuid: String, query: String? = nil, limit: Int? = nil,
                          sort: String? = nil, order: String? = nil,
                          scope: String? = nil, scopeId: Int64? = nil, recentDays: Int? = nil,
                          fields: String? = nil, filterJSON: String? = nil, browseJSON: String? = nil) -> URL {
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed) ?? s }
        var items: [String] = []
        if let q = query, !q.isEmpty { items.append("q=\(enc(q))") }
        if let limit { items.append("per=\(limit)") }
        if let sort { items.append("sort=\(enc(sort))") }
        if let order { items.append("order=\(enc(order))") }
        if let scope { items.append("scope=\(enc(scope))") }
        if let scopeId { items.append("scopeId=\(scopeId)") }
        if let recentDays { items.append("recentDays=\(recentDays)") }
        if let fields, !fields.isEmpty { items.append("fields=\(enc(fields))") }
        if let filterJSON, !filterJSON.isEmpty { items.append("filter=\(enc(filterJSON))") }
        if let browseJSON, !browseJSON.isEmpty { items.append("browse=\(enc(browseJSON))") }
        let urlStr = apiBase + "/libraries/\(uuid)/books" + (items.isEmpty ? "" : "?" + items.joined(separator: "&"))
        return URL(string: urlStr)!
    }

    /// POST /api/v1/libraries/:uuid/books → AddBooksReplyDTO
    func add(uuid: String, req: AddBooksRequestDTO) throws -> AddBooksReplyDTO {
        let body = try encoder.encode(req)
        let data = try request(makeURL("/libraries/\(uuid)/books"), method: "POST", body: body)
        do {
            return try decoder.decode(AddBooksReplyDTO.self, from: data)
        } catch {
            throw APIError.decode(error)
        }
    }

    /// DELETE /api/v1/libraries/:uuid/books/:id
    func remove(uuid: String, id: Int, trash: Bool) throws {
        var urlStr = apiBase + "/libraries/\(uuid)/books/\(id)"
        if trash { urlStr += "?trash=1" }
        _ = try request(URL(string: urlStr)!, method: "DELETE")
    }

    /// PATCH /api/v1/libraries/:uuid/books/:id
    func patch(uuid: String, id: Int, body: BookPatchDTO) throws {
        let data = try encoder.encode(body)
        _ = try request(makeURL("/libraries/\(uuid)/books/\(id)"), method: "PATCH", body: data)
    }

    /// GET /api/v1/libraries/:uuid/books/:id/detail → JSON Data（BookDetailDTO）
    func detail(uuid: String, id: Int) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/books/\(id)/detail"))
    }

    /// GET /api/v1/libraries/:uuid/facets/:field → JSON Data（[String]）
    func facets(uuid: String, field: String) throws -> Data {
        try request(try makeFacetsURL(uuid: uuid, field: field))
    }

    /// GET /api/v1/libraries/:uuid/shelves → JSON Data（[ShelfDTO]）
    func shelves(uuid: String) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/shelves"))
    }

    /// GET /api/v1/me → JSON Data（MeReply）
    func me() throws -> Data {
        try request(makeURL("/me"))
    }

    /// POST /api/v1/libraries/:uuid/unlock → JSON Data（UnlockReply）
    /// body は {"password": ...}（LockRequest と同一 wire 形を再利用）。
    func unlock(uuid: String, password: String) throws -> Data {
        let body = try encoder.encode(LockRequest(password: password))
        return try request(makeURL("/libraries/\(uuid)/unlock"), method: "POST", body: body)
    }

    // MARK: - 棚 CRUD

    func shelfCreate(uuid: String, body: ShelfCreateRequest) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/shelves"), method: "POST", body: try encoder.encode(body))
    }
    func shelfDelete(uuid: String, id: Int64) throws {
        _ = try request(makeURL("/libraries/\(uuid)/shelves/\(id)"), method: "DELETE")
    }
    func shelfPatch(uuid: String, id: Int64, body: ShelfUpdateRequest) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/shelves/\(id)"), method: "PATCH", body: try encoder.encode(body))
    }
    func shelfConditionsGet(uuid: String, id: Int64) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/shelves/\(id)/conditions"))
    }
    func shelfConditionsPut(uuid: String, id: Int64, conditionsJSON: Data) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/shelves/\(id)/conditions"), method: "PUT", body: conditionsJSON)
    }
    func shelfBooksAdd(uuid: String, id: Int64, bookIDs: [Int]) throws {
        let body = try encoder.encode(ShelfBooksRequest(bookIDs: bookIDs))
        _ = try request(makeURL("/libraries/\(uuid)/shelves/\(id)/books"), method: "POST", body: body)
    }
    func shelfBooksRemove(uuid: String, id: Int64, bookIDs: [Int]) throws {
        let body = try encoder.encode(ShelfBooksRequest(bookIDs: bookIDs))
        _ = try request(makeURL("/libraries/\(uuid)/shelves/\(id)/books"), method: "DELETE", body: body)
    }

    // MARK: - ライブラリ管理

    func watchGet(uuid: String) throws -> Data { try request(makeURL("/libraries/\(uuid)/watch-config")) }
    func watchPut(uuid: String, configJSON: Data) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/watch-config"), method: "PUT", body: configJSON)
    }
    /// G72 B19②: POST /libraries/{uuid}/watch/scan-now（本文なし・admin）。
    func makeWatchScanNowRequest(uuid: String) -> URLRequest {
        makeRequest(makeURL("/libraries/\(uuid)/watch/scan-now"), method: "POST")
    }
    func watchScanNow(uuid: String) throws { _ = try send(makeWatchScanNowRequest(uuid: uuid)) }
    /// G72 B19②: POST /libraries/{uuid}/watch/import-existing（`ImportExistingRequest`・admin）。
    /// その監視フォルダの取り込み済みの記録（baseline）を消し、中のファイルを取り込み直させる。
    func makeWatchImportExistingRequest(uuid: String, folderID: String) throws -> URLRequest {
        let body = try encoder.encode(ImportExistingRequest(folderID: folderID))
        return makeRequest(makeURL("/libraries/\(uuid)/watch/import-existing"), method: "POST", body: body)
    }
    func watchImportExisting(uuid: String, folderID: String) throws {
        _ = try send(makeWatchImportExistingRequest(uuid: uuid, folderID: folderID))
    }
    /// G27a Task6: `currentPassword` は既存ロックの変更時のみ必須（新規設定時は nil で良い）。
    func lockSet(uuid: String, password: String, currentPassword: String? = nil) throws {
        let body = try encoder.encode(LockRequest(password: password, currentPassword: currentPassword))
        _ = try request(makeURL("/libraries/\(uuid)/lock"), method: "POST", body: body)
    }
    /// G27a Task6: `currentPassword` は既存ロックがある場合のみ必須。nil のときはボディ自体を
    /// 送らない（サーバは空ボディを「現パスワード無し」として扱う＝ロックが無い庫への後方互換）。
    func lockClear(uuid: String, currentPassword: String? = nil) throws {
        var body: Data? = nil
        if let currentPassword {
            body = try encoder.encode(LockRemoveRequest(currentPassword: currentPassword))
        }
        _ = try request(makeURL("/libraries/\(uuid)/lock"), method: "DELETE", body: body)
    }
    func importGet(uuid: String) throws -> Data { try request(makeURL("/libraries/\(uuid)/import-config")) }
    func importPut(uuid: String, body: ImportConfigDTO) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/import-config"), method: "PUT", body: try encoder.encode(body))
    }
    func importGlobalGet() throws -> Data { try request(makeURL("/import-config")) }
    func importGlobalPut(body: GlobalImportConfigDTO) throws -> Data {
        try request(makeURL("/import-config"), method: "PUT", body: try encoder.encode(body))
    }
    func relink(uuid: String, id: Int, newPath: String) throws {
        let body = try encoder.encode(RelinkRequest(newPath: newPath))
        _ = try request(makeURL("/libraries/\(uuid)/books/\(id)/relink"), method: "POST", body: body)
    }
    func dedup(uuid: String) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/duplicates/scan"), method: "POST")
    }

    // MARK: - 整合性検査（G27a）

    /// POST /api/v1/libraries/{uuid}/integrity/scan → JSON Data（IntegrityScanReply）
    /// 実測 65 候補 ≈ 4 分（1 冊 ≈ 3.46s）。URLSession の既定 60s では確実にタイムアウトし、
    /// クライアント側が諦めてもサーバ側の走査は続き、終わるまでの再実行は 409 `scan_in_progress` で断られる。
    /// この呼び出しだけ長いタイムアウトを与える（他のリクエストの既定は変えない）。
    /// 同期 1 リクエストで待つ形自体は既知の制約 — 非同期ジョブ化＋ポーリングは Phase G27b で検討する。
    func integrityScan(uuid: String) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/integrity/scan"), method: "POST", timeout: 1800)
    }

    /// GET /api/v1/libraries/{uuid}/integrity/summary → JSON Data（IntegritySummaryReply）
    func integritySummary(uuid: String) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/integrity/summary"))
    }

    /// GET /api/v1/libraries/{uuid}/integrity/list?status=… → JSON Data（IntegrityListReply）
    func integrityList(uuid: String, status: String) throws -> Data {
        try request(makeIntegrityListURL(uuid: uuid, status: status))
    }

    // MARK: - フル CRC スキャン（非同期ジョブ・G27b Task5）
    //
    // 実測 4.464 秒/冊・22,880 冊規模で約 31 時間かかる。integrityScan（簡易チェック）と違い
    // 「サーバ側は非同期ジョブとして開始・クライアントは 202 を確認したらすぐ返る」設計にする
    // ―― タイムアウトを延ばして待つやり方はここでは通用しない（確実にタイムアウトする）。

    /// POST /api/v1/libraries/{uuid}/integrity/full-scan {mode} → 202（起動受理）。
    /// 実行中に再度呼ぶとサーバは 409 を返す（`APIError.http(status: 409)` として throw される。
    /// 呼び出し側で明示的にハンドルすること）。
    @discardableResult
    func startFullScan(uuid: String, mode: String) throws -> Data {
        let body = try encoder.encode(FullScanStartRequest(mode: mode))
        return try request(makeURL("/libraries/\(uuid)/integrity/full-scan"), method: "POST", body: body)
    }

    /// GET /api/v1/libraries/{uuid}/maintenance/status → JSON Data（MaintenanceStatusReply）
    /// full-scan に限らず complete-metadata/compress-covers も同じ registry を共有するため、
    /// このエンドポイントは「今その庫で走っているジョブ全般」の状態を返す。
    func maintenanceStatus(uuid: String) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/maintenance/status"))
    }

    /// POST /api/v1/libraries/{uuid}/maintenance/cancel → 204（実行中ジョブが無くても no-op で 204）。
    /// full-scan 専用の中断エンドポイントは無い ―― 既存のこのエンドポイントをそのまま使う。
    func maintenanceCancel(uuid: String) throws {
        _ = try request(makeURL("/libraries/\(uuid)/maintenance/cancel"), method: "POST")
    }

    // MARK: - グラント CRUD（admin）

    /// GET /api/v1/grants → JSON Data（[GrantSummaryDTO]・token を含まない）
    func grantList() throws -> Data { try request(makeURL("/grants")) }
    /// POST /api/v1/grants → JSON Data（GrantDTO・token を含む）
    func grantCreate(body: GrantCreateRequest) throws -> Data {
        try request(makeURL("/grants"), method: "POST", body: try encoder.encode(body))
    }
    /// PATCH /api/v1/grants/:id → JSON Data（GrantSummaryDTO・token を含まない）
    func grantUpdate(id: String, body: GrantUpdateRequest) throws -> Data {
        try request(try makeGrantURL(id: id), method: "PATCH", body: try encoder.encode(body))
    }
    /// DELETE /api/v1/grants/:id
    func grantDelete(id: String) throws {
        _ = try request(try makeGrantURL(id: id), method: "DELETE")
    }

    // MARK: - stamp / label（per-library）

    /// POST /api/v1/libraries/:uuid/books/stamp → JSON Data（StampApplyReply）
    func stampApply(uuid: String, body: StampApplyRequest) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/books/stamp"), method: "POST", body: try encoder.encode(body))
    }
    /// GET /api/v1/libraries/:uuid/stamp-definitions → JSON Data（StampDefinitionsDTO）
    func stampDefinitionsGet(uuid: String) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/stamp-definitions"))
    }
    /// PUT /api/v1/libraries/:uuid/stamp-definitions（body は StampDefinitionsDTO の JSON）
    func stampDefinitionsPut(uuid: String, json: Data) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/stamp-definitions"), method: "PUT", body: json)
    }
    /// GET /api/v1/libraries/:uuid/label-settings → JSON Data（LabelSettingsDTO）
    func labelGet(uuid: String) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/label-settings"))
    }
    /// PUT /api/v1/libraries/:uuid/label-settings（body は LabelSettingsDTO の JSON）
    func labelPut(uuid: String, json: Data) throws -> Data {
        try request(makeURL("/libraries/\(uuid)/label-settings"), method: "PUT", body: json)
    }

    // MARK: - ライブラリ開閉（ローカル制御専用・G27b Task7）
    //
    // /api/v1 配下ではなく /local 配下（apiBase を経由しない）。共有サーバにはこのルート自体が
    // 存在しない（LibraryServerConfig.enableLocalLibraryControl は LocalControlController だけが true）。

    /// POST /local/libraries/open {path} → JSON Data（OpenLibraryReply）
    func openLibrary(path: String) throws -> Data {
        let body = try encoder.encode(OpenLibraryRequest(path: path))
        let url = URL(string: endpoint.baseURL + "/local/libraries/open")!
        return try request(url, method: "POST", body: body)
    }

    /// POST /local/libraries/close {uuid} → 204
    func closeLibrary(uuid: String) throws {
        let body = try encoder.encode(CloseLibraryRequest(uuid: uuid))
        let url = URL(string: endpoint.baseURL + "/local/libraries/close")!
        _ = try request(url, method: "POST", body: body)
    }

    /// G39: GET /local/libraries/:uuid/finder-tags → 同期対象・走行中・施錠中。
    func finderTagStatus(uuid: String) throws -> Data {
        let url = URL(string: endpoint.baseURL + "/local/libraries/\(uuid)/finder-tags")!
        return try request(url)
    }

    /// G39: PUT /local/libraries/:uuid/finder-tags → 同期対象の項目を変える（nil＝同期しない）。
    func finderTagSetField(uuid: String, field: String?) throws -> Data {
        let body = try encoder.encode(FinderTagSyncFieldRequest(field: field))
        let url = URL(string: endpoint.baseURL + "/local/libraries/\(uuid)/finder-tags")!
        return try request(url, method: "PUT", body: body)
    }

    /// G39: POST /local/libraries/:uuid/finder-tags/resync → 同期の結果。
    ///
    /// **同期が終わるまでサーバが応答を返さない。**12,000 冊で実測 0.4 秒だが、
    /// `mdfind` が遅いといくらでも伸びるので、既定より長い待ちを与える。
    func finderTagResync(uuid: String) throws -> Data {
        let url = URL(string: endpoint.baseURL + "/local/libraries/\(uuid)/finder-tags/resync")!
        return try request(url, method: "POST", timeout: 600)
    }

    /// G47: POST /local/libraries/:uuid/rename-files → 改名の計画／実行結果。
    ///
    /// `apply` が false（既定）ならファイルは 1 つも動かず、計画のみが返る。
    func renameFiles(uuid: String, body: RenameFilesRequest) throws -> Data {
        let url = URL(string: endpoint.baseURL + "/local/libraries/\(uuid)/rename-files")!
        let payload = try encoder.encode(body)
        return try request(url, method: "POST", body: payload, timeout: 600)
    }
}
