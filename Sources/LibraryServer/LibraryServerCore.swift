// SPDX-License-Identifier: MIT
import Foundation
import AppCore
import LibraryStore
import ArchiveAdapter
import Hummingbird
import HummingbirdCore
import NIOCore
import LibraryServerAPI
import StackroomFormat
import ImageIO
import OSLog
import StackNestL10n

/// LibraryServer の設定（4.1b でアプリ設定 UI から渡される）。
public struct LibraryServerConfig: Sendable {
    public var host: String
    public var port: Int
    /// デバイス認証用の共有トークン（QR でクライアントに渡す）。読み取り（R）ロール。
    public var token: String
    /// 編集（RW）ロール用トークン。未生成は nil（その場合 RW 認証はできず R のみ）。
    public var editToken: String?
    /// 画像縮小器（既定は縮小しない Passthrough）。App は ImageIOTranscoder を注入する。
    public var transcoder: any ImageTranscoding
    /// 本を開く処理。試験が、途中で止まれる本に差し替える。
    var makeContent: @Sendable (String, UserExtensionMap) throws -> any BookContent = {
        try BookContentFactory.make(path: $0, userExtensions: $1)
    }
    /// 本ごと pageDirection が未設定のときの既定方向（アプリ起動時にスナップショット）。
    /// manifest エンドポイントが null を返さずに実効方向を返すために使う（4.1c）。
    public var defaultPageDirection: PageDirection
    /// 本のメタデータをサーバ経由で変更したとき App に通知する（libraryUUID, bookID）。
    /// App は該当ライブラリのインメモリ本モデルを DB から更新して GUI（詳細ペイン等）へ反映する。
    public var onBookChanged: (@Sendable (String, Int) -> Void)?
    /// 4.2c-6a: ライブラリ設定（スタンプ定義など）をサーバ経由で変更したとき App に通知する
    /// （libraryUUID）。App は該当ライブラリのインメモリ設定を DB から再読込して GUI に反映する。
    public var onLibrarySettingsChanged: (@Sendable (String) -> Void)?
    /// 実ファイルをゴミ箱へ送る注入関数（macOS は FileManager.trashItem を注入）。
    /// nil のとき DELETE ?trash=true は拒否（Linux/ヘッドレス portable のため core は直接 trash しない）。
    /// G16 A3: 戻り値はゴミ箱内での実ファイルの行き先（FileManager.trashItem の resultingItemURL）。
    /// DELETE ハンドラがこれを TrashRestoreTracker に記録し、restore がサーバー側の記録のみを
    /// 使ってファイルを元の場所へ移動し戻す（クライアント供給パスは使わない・G16 A3 セキュリティ修正）。
    public var trashFile: (@Sendable (URL) throws -> URL?)?
    /// 本の追加/削除など行集合が変わったとき App に通知する（libraryUUID）。App は該当ライブラリの
    /// 表示リストを全リロードする（onBookChanged はメタ更新用で行の挿入/削除は反映できないため）。
    public var onLibraryStructureChanged: (@Sendable (String) -> Void)?
    /// true でアプリ Web UI を配信せず /docs（Redoc）を / に出す（ローカルエンドポイント用）。
    public var apiOnly: Bool
    /// true のとき、W トークン（`editToken`）だけを admin tier として扱う（R トークンは照らさない）。
    public var adminTier: Bool
    /// グラント解決クロージャ（毎リクエスト現在値を返す＝ライブ反映・C-③a）。
    /// nil = 旧来の token/editToken 経路。本番は { GrantStore.list() } を注入する。
    public var grantsProvider: (@Sendable () -> [Grant])?
    /// G23 (m4): grant の読み書きを集約するリポジトリ。設定すると CRUD の read/write が
    /// 両方ここを通り、`grantsProvider` 未設定なら認証もここから読む（read と write が同じ源）。
    /// nil = 従来どおり `GrantStore`（UserDefaults.standard）を直接使う。
    public var grantRepository: (any GrantRepository)?
    /// G12b-3a: 監視フォルダの「今すぐスキャン」がリクエストされたとき App に通知する（libraryUUID）。
    /// App は該当ライブラリの FolderWatcher の scanNow() を発火する。
    public var onScanNowRequested: (@Sendable (String) -> Void)?
    /// G21 #6-2: true のとき `buildApplication()` が起動時に古い実行時 temp（`stacknest-arc-*`,
    /// 24h TTL）を掃除する。既定は false — `buildApplication()` は `swift test` から ~90 箇所で
    /// 直接呼ばれるため、既定 true にすると実マシンの実 `$TMPDIR` を毎テスト実行のたびに触ってしまう
    /// （実運用の他インスタンスの temp を誤って掃除しかねない）。実サーバ起動経路
    /// （ServerController.start / LocalControlController.startIfEnabled）だけが true を渡す。
    public var sweepRuntimeTempOnStartup: Bool
    /// G27b Task7: `/local/libraries/open` `/local/libraries/close` ルートを登録するかどうか。
    /// 任意パスを開ける API は実質的なファイルシステム探索になるため、**既定は false**。
    /// true にできるのは `LocalControlController`（127.0.0.1 専用）だけ — `ServerController`
    /// （共有サーバ）は絶対に true にしないこと。これがルートの有無そのものを分ける唯一のゲートで、
    /// フラグが false の buildApplication() はこのルートを一切登録しない（tier 判定より手前の防御・
    /// 共有サーバ側では 404 になる）。
    /// G81: 本の詳細（`/detail` と PATCH の応答）に `path` を載せるかどうかもこのフラグで決まる
    /// （true のときに admin の要求にだけ載せる）。別の用途でこのフラグを立てないこと。
    public var enableLocalLibraryControl: Bool
    /// 庫を「開く」実装（App 層が注入）。既存の GUI ウィンドウ経路（openWindow）に乗せるため、
    /// 実装はロック取得・初回起動・状態復元をすべて App 層に委ねる。戻り値は開いた（または既に
    /// 開いていた）庫の UUID。失敗は `LocalLibraryControlError` を投げること（App 層は Hummingbird
    /// を知らなくて済むよう、ルートハンドラ側でこれを HTTPError にマップする）。
    public var openLibrary: (@Sendable (URL) async throws -> String)?
    /// 庫を「閉じる」実装（App 層が注入）。該当 UUID のウィンドウを閉じる。
    public var closeLibrary: (@Sendable (String) async throws -> Void)?
    /// G39: 稼働中アプリが持つ Finder タグ同期の状態を返す（App 層が注入）。
    /// nil を返したら「その UUID の庫はアプリで開いていない」の意（ハンドラが 404 にする）。
    public var finderTagSyncStatus: (@Sendable (String) async -> FinderTagSyncStatusReply?)?
    /// G39: 稼働中アプリに手動再照合をさせ、**終わるまで待って**結果を返す（App 層が注入）。
    ///
    /// ★ **アプリの `startFinderTagSync` をそのまま呼ぶこと。**ここでサーバが自前に
    /// `FinderTagSync.sync` を回すと、施錠ゲート・二重起動の抑止・通知という
    /// App 層の不変条件を丸ごと迂回する 2 本目の経路ができる。spec §5 が
    /// 「照合 1 本に集約」と決めているのはまさにこれを避けるため。
    public var resyncFinderTags: (@Sendable (String) async -> FinderTagResyncReply?)?
    /// G39: 同期対象の項目を変える（App 層が注入）。第 2 引数 nil＝同期しない。
    /// **`AppState.setFinderTagSyncField` を呼ぶこと** —— 前回同期値の全消しはその中でしか
    /// 行われず、迂回すると別項目の値を「前回のタグ」と誤認して実在しない削除を検出する。
    public var setFinderTagSyncField: (@Sendable (String, String?) async -> FinderTagSyncStatusReply?)?
    /// G47: メタデータでのファイル名変更（ローカル制御専用）。
    /// **`apply` が true でない限りファイルを動かさないこと。**
    public var renameFiles: (@Sendable (String, RenameFilesRequest) async -> RenameFilesReply?)?
    /// G60: 本専用の読み取りトークンの保存先（ハッシュだけを持つ）。nil ならこの口では
    /// 受け付けず、`POST …/viewer-token` も 501 を返す。本番は `ViewerTokenStore.shared`。
    public var viewerTokens: ViewerTokenStore?
    /// G60: この口の発行先。共有サーバは `.sharedServer`、127.0.0.1 の口は `.localEndpoint`。
    /// 別の口で発行したトークンは「知らないトークン」（401）として扱う。
    public var viewerTokenIssuer: ViewerTokenIssuer
    /// G60: false のとき grant・R/RW トークンを一切受け付けない（本専用トークンだけの口）。
    /// 「ローカルコントロールを許可」が OFF で「読書位置を同期する」が ON の 127.0.0.1 の口で使う。
    public var acceptsPrincipalTokens: Bool
    /// `?token=` のクエリで鍵を受けるか。true でも受けるのは `GET /api/v1/events` のセッションの鍵だけ
    /// （`EventSource` はヘッダを付けられない）。共有サーバは true、127.0.0.1 の口は false。
    public var acceptsQueryCredential: Bool
    /// G60 v3（spec §5.8・試用）: リモートの本の中継。127.0.0.1 の口だけに付ける（nil なら中継のルートを生やさない）。
    /// 付けるなら `viewerTokenIssuer` は `.localEndpoint` でなければならない（`relayConfigurationIsValid`。
    /// `LibraryServerCore.init` が precondition で確かめ、ルートの登録も同じ条件で絞る）。
    public var viewerRelay: ViewerRelayConfig?
    /// G64: 足した拡張子の一覧（書庫を持つ Mac の一覧）。既定は App の `UserExtensionStore.shared` の今の値。
    /// 取り込み・manifest・表紙はこの値で分類する（テストは固定の一覧を渡す）。1 回の要求は 1 回だけ読む。
    public var userExtensions: @Sendable () -> UserExtensionMap
    /// この口で、ファイルの場所を指定する操作を許すか。1 回の要求で読むたびに今の値を返す。
    /// 既定は false（許さない）。`/me` の `pathOperationsAllowed` で知らせる。
    public var allowsPathOperations: @Sendable () -> Bool
    /// この口が受ける authority（`Host`）の集合（`ホスト:ポート`。大文字小文字は問わない）。
    /// nil なら authority をこの集合では確かめない（共有の口。共有の口の Host は `sharedHostNames`）。nil でない口では、集合に無い authority・`Origin` のある要求・
    /// `Sec-Fetch-Site` が `same-origin`・`none` 以外の要求を 403 にする（`EndpointGateMiddleware`）。
    /// 127.0.0.1 の口（`LocalControlController.makeConfig`）だけが入れる。`apiOnly`・`adminTier` からは導かない。
    public var allowedAuthorities: Set<String>?
    /// 「Tailscale からの接続だけ受ける」。要求のたびに呼ぶ。nil を返せば確かめない（OFF）。
    /// 配列を返せば ON で、配列はこの Mac の今の Tailscale のアドレスとそれを持つインターフェースの組（`getifaddrs` から得たもの）。
    /// ON のときは、相手が Tailscale の範囲で受けた側がその配列のどれかで、相手へ返す経路がその項目のインターフェースを通る
    /// （相手がその配列のどれかなら経路は見ない）要求と、両側が loopback の要求だけを通し、
    /// ほかは 403（`EndpointGateMiddleware`）。欄が nil なら確かめない（127.0.0.1 の口）。
    public var tailscaleOnlyPeers: (@Sendable () -> [TailscaleLocalAddress]?)?
    /// 共有の口が受ける Host の名前（小文字の集合。この Mac の名前）。要求のたびに呼ぶ。
    /// あれば、IP アドレス・`localhost`・この集合の名前以外の Host と、Host の無い要求を 403 にする
    /// （`isAllowedSharedHost`・`EndpointGateMiddleware`）。nil なら Host を確かめない（試験の既定と 127.0.0.1 の口）。
    /// `allowedAuthorities` のある口では使わない。
    public var sharedHostNames: (@Sendable () -> Set<String>)?
    /// 施錠が掛かっている書庫の数を出さないか（この要求が解錠したかは問わない）。true なら
    /// `GET /libraries` の `bookCount` を 0 にし、`/events` の保守のイベントの `done`・`total`・`count` を 0 にする
    /// （種類は流す。数は `maintenance/status` で取る）。既定は true。127.0.0.1 の口
    /// （`LocalControlController.makeConfig`）だけが false にする。
    public var hidesLockedLibraryCounts: Bool
    /// 外部ビューアからの開き直しの頼み（`POST /api/v1/viewer/reopen`）。nil なら道を生やさない（404）。
    /// 127.0.0.1 の口だけに付ける。`viewerTokenIssuer` が `.localEndpoint` で、`allowedAuthorities` がある口
    /// （口の門が `Host` と `Origin` を確かめる口）でなければ、渡しても道は生えない。
    public var viewerReopen: ViewerReopenEndpoint?

    /// G60 v3: 中継を付けてよい形か（中継は 127.0.0.1 の口だけ＝発行先 `.localEndpoint` の口だけ）。
    /// 共有サーバ（`.sharedServer`）に誤って中継を渡すと、ネットワークの向こうからリモートのサーバへ
    /// 取り次ぐ口になってしまうので、組み立ての時点で止める。
    static func relayConfigurationIsValid(viewerRelay: ViewerRelayConfig?, issuer: ViewerTokenIssuer) -> Bool {
        viewerRelay == nil || issuer == .localEndpoint
    }
    // dual-stack 化は呼び出し側が host: "::" を明示注入する
    // （Linux は v6only sysctl 依存のため既定は互換性優先の 0.0.0.0）。
    public init(host: String = "0.0.0.0", port: Int, token: String,
                editToken: String? = nil,
                transcoder: any ImageTranscoding = PassthroughTranscoder(),
                defaultPageDirection: PageDirection = .rightToLeft,
                onBookChanged: (@Sendable (String, Int) -> Void)? = nil,
                onLibrarySettingsChanged: (@Sendable (String) -> Void)? = nil,
                trashFile: (@Sendable (URL) throws -> URL?)? = nil,
                onLibraryStructureChanged: (@Sendable (String) -> Void)? = nil,
                apiOnly: Bool = false,
                adminTier: Bool = false,
                grantsProvider: (@Sendable () -> [Grant])? = nil,
                grantRepository: (any GrantRepository)? = nil,
                onScanNowRequested: (@Sendable (String) -> Void)? = nil,
                sweepRuntimeTempOnStartup: Bool = false,
                enableLocalLibraryControl: Bool = false,
                openLibrary: (@Sendable (URL) async throws -> String)? = nil,
                closeLibrary: (@Sendable (String) async throws -> Void)? = nil,
                finderTagSyncStatus: (@Sendable (String) async -> FinderTagSyncStatusReply?)? = nil,
                resyncFinderTags: (@Sendable (String) async -> FinderTagResyncReply?)? = nil,
                setFinderTagSyncField: (@Sendable (String, String?) async -> FinderTagSyncStatusReply?)? = nil,
                renameFiles: (@Sendable (String, RenameFilesRequest) async -> RenameFilesReply?)? = nil,
                viewerTokens: ViewerTokenStore? = nil,
                viewerTokenIssuer: ViewerTokenIssuer = .sharedServer,
                acceptsPrincipalTokens: Bool = true,
                acceptsQueryCredential: Bool = true,
                viewerRelay: ViewerRelayConfig? = nil,
                userExtensions: @escaping @Sendable () -> UserExtensionMap = { UserExtensionStore.shared.snapshot },
                allowsPathOperations: @escaping @Sendable () -> Bool = { false },
                allowedAuthorities: Set<String>? = nil,
                tailscaleOnlyPeers: (@Sendable () -> [TailscaleLocalAddress]?)? = nil,
                sharedHostNames: (@Sendable () -> Set<String>)? = nil,
                hidesLockedLibraryCounts: Bool = true,
                viewerReopen: ViewerReopenEndpoint? = nil) {
        self.host = host
        self.port = port
        self.token = token
        self.editToken = editToken
        self.transcoder = transcoder
        self.defaultPageDirection = defaultPageDirection
        self.onBookChanged = onBookChanged
        self.onLibrarySettingsChanged = onLibrarySettingsChanged
        self.trashFile = trashFile
        self.onLibraryStructureChanged = onLibraryStructureChanged
        self.apiOnly = apiOnly
        self.adminTier = adminTier
        self.grantsProvider = grantsProvider
        self.grantRepository = grantRepository
        self.onScanNowRequested = onScanNowRequested
        self.sweepRuntimeTempOnStartup = sweepRuntimeTempOnStartup
        self.enableLocalLibraryControl = enableLocalLibraryControl
        self.openLibrary = openLibrary
        self.closeLibrary = closeLibrary
        self.finderTagSyncStatus = finderTagSyncStatus
        self.resyncFinderTags = resyncFinderTags
        self.setFinderTagSyncField = setFinderTagSyncField
        self.renameFiles = renameFiles
        self.viewerTokens = viewerTokens
        self.viewerTokenIssuer = viewerTokenIssuer
        self.acceptsPrincipalTokens = acceptsPrincipalTokens
        self.acceptsQueryCredential = acceptsQueryCredential
        self.viewerRelay = viewerRelay
        self.userExtensions = userExtensions
        self.allowsPathOperations = allowsPathOperations
        self.allowedAuthorities = allowedAuthorities
        self.tailscaleOnlyPeers = tailscaleOnlyPeers
        self.sharedHostNames = sharedHostNames
        self.hidesLockedLibraryCounts = hidesLockedLibraryCounts
        self.viewerReopen = viewerReopen
    }
}

/// G27b Task7: ローカル制御のライブラリ開閉クロージャ（`LibraryServerConfig.openLibrary` /
/// `closeLibrary`）が投げるエラー。App 層は Hummingbird 型を知らずに済み、
/// LibraryServerCore 側のルートハンドラがこれを適切な HTTPError にマップする。
public enum LocalLibraryControlError: Error, Sendable {
    /// 指定パスが存在しない、またはライブラリバンドルとして妥当でない。
    case invalidPath(String)
    /// close で指定した UUID の庫が（このプロセス内で）開いていない。
    case notFound
    /// open 後、庫のロード完了（AppState 登録）を待ったがタイムアウトした。
    case timeout
    /// アプリの起動が完了しておらず openWindow を呼べる状態にない（起動直後の極めて短い窓）。
    case bridgeUnavailable
}

/// LibraryServer 共通の RequestContext。JSON の Date を ISO8601 に固定する
/// （Hummingbird 2.25 の既定も ISO8601 だが、upstream の既定変更に依存しないよう明示。
/// テスト側デコーダも .iso8601 で一致させること — plan 設計ノート）。
public struct LibraryRequestContext: RequestContext {
    public var coreContext: CoreRequestContextStorage
    /// 提示トークンのロール。BearerAuthMiddleware が認証成功時に刻む（既定 .read）。
    public var role: TokenRole = .read
    /// アクセス階層（read/edit/admin）。BearerAuthMiddleware が認証成功時に刻む（既定 .read）。
    public var tier: AccessTier = .read
    /// グラントで許可されたライブラリスコープ。BearerAuthMiddleware が認証成功時に刻む。
    /// 既定は空（どの書庫も許さない）。刻まれていない要求が書庫を読めないようにするため。
    public var scope: GrantScope = .libraries([])
    /// G23 (M3): 認証された grant の id（監査・grant の照合に使う）。**トークンの生値は入れない**。
    /// 固定トークン経路では `"legacy"` のまま。書庫の鍵と unlock のレート制限の主体は `libraryPrincipal`。
    public var grantID: String = "legacy"
    /// 固定トークン（読み取り・編集）で認証されたときの主体の名前（`SessionTokenStore.bucket(grantToken:grantID:)`。
    /// 鍵の SHA-256 の先頭から作り、平文は入れない）。grant・本専用トークンでは nil。
    public var fixedCredentialPrincipal: String? = nil
    /// G60: 本専用トークンで認証されたとき、読める 1 冊。BearerAuthMiddleware が刻む（既定 nil）。
    public var viewerBook: ViewerBookAccess? = nil
    /// 要求が届いた時刻。順番待ちの締め切りはここから数える（書庫の解決で待った時間も含む）。
    public internal(set) var receivedAt: ContinuousClock.Instant
    /// 相手のアドレス（接続のソケットから控える。取れなければ nil）。口の門の「Tailscale だけ」の判定に使う。
    var remoteAddress: SocketAddress?
    /// 受けた側（この Mac）のアドレス。`::` で待ち受けると IPv4 は `::ffff:` の形で入る。
    var localAddress: SocketAddress?
    /// この要求の接続。本文を受け取らない相手の接続を切るときに使う。
    let channel: any Channel

    public init(source: Source) {
        self.coreContext = .init(source: source)
        self.receivedAt = .now
        self.remoteAddress = source.channel.remoteAddress
        self.localAddress = source.channel.localAddress
        self.channel = source.channel
    }

    /// 本文を読む前に `Content-Type: application/json` を確かめる（違えば 415）。日付は ISO8601。
    public var requestDecoder: JSONContentTypeRequestDecoder {
        JSONContentTypeRequestDecoder()
    }

    public var responseEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

/// BearerAuthMiddleware が値型コンテキストへロールと tier を刻めるよう、role/tier/scope を get/set 可能にする制約。
/// 認証ミドルウェアはこの protocol への準拠だけを要求し、具体コンテキストに依存しない。
public protocol RoleHoldingContext {
    var role: TokenRole { get set }
    var tier: AccessTier { get set }
    var scope: GrantScope { get set }
    /// G23 (M3): 認証された grant の id（固定トークン経路は "legacy"）。書庫の鍵の主体は `libraryPrincipal`。
    var grantID: String { get set }
    /// 固定トークンで認証されたときの、鍵ごとの主体の名前（それ以外は nil）。
    var fixedCredentialPrincipal: String? { get set }
    /// G60: 本専用トークンで認証されたときの 1 冊（それ以外は nil）。
    var viewerBook: ViewerBookAccess? { get set }
}
extension LibraryRequestContext: RoleHoldingContext {}

extension RoleHoldingContext {
    /// 書庫の鍵と解錠の試行を数える主体。固定トークンは鍵ごと（読み取りと編集を分ける）、
    /// grant・本専用トークンは `grantID`。`grantID` そのものの意味（監査・grant の照合）は変えない。
    public var libraryPrincipal: String { fixedCredentialPrincipal ?? grantID }

    /// 重い要求の順番待ちを数える主体。本の鍵は鍵ごとではなく発行元で数える（何本発行しても 1 つの主体）。
    /// 発行元の無い本の鍵（アプリが手元で出したもの）は、まとめて 1 つの主体にする。
    var loadPrincipal: String {
        guard let viewerBook else { return libraryPrincipal }
        return viewerBook.issuer ?? "local-viewer"
    }

    /// .edit 以上の tier でなければ 403 を投げる。
    public func requireEdit() throws { guard tier >= .edit else { throw HTTPError(.forbidden) } }
    /// .admin tier（最高位）でなければ 403 を投げる。`>=` は将来 tier 追加時の安全側既定。
    public func requireAdmin() throws { guard tier >= .admin else { throw HTTPError(.forbidden) } }
}

/// ファセット / ブラウズで受け付ける列名の許可リスト（SQL injection 防御・4.2b-1b-2b）。
/// BrowserPaneState.BrowseField.allCases から生成するため enum の変更に自動追従する。
let allowedFacetColumns: Set<String> = Set(
    BrowserPaneState.BrowseField.allCases.map { $0.sqlColumn }
)

/// #5: books ページングの `page` 上限。`(page - 1) * per` が Int をオーバーフローしないよう、
/// `per` の最大クランプ値（500・BooksQuery 構築時に `min(500, ...)` で保証）を基準に、
/// `(page - 1) * 500` が Int.max を超えない最大の page を許容する。実データの total は
/// 遥かに小さいため、この上限を超えるページは既存の「start >= total → 空スライス」に必ず乗る
/// （正当な小さい page 値の挙動は変えない・regression なし）。
let maxSafeBooksPage: Int = Int.max / 500

/// #3: `inner` スコープが `outer` スコープの部分集合かどうか（grants 一覧/PATCH/DELETE の scope フィルタで使用）。
/// - `outer == .all`（グローバル admin）: 常に true（全 grant を閲覧/操作できる）。
/// - `outer == .libraries(...)`（scope 限定 admin）:
///   - `inner == .all` は false とする（.all は「無制限」であり、限定スコープの部分集合ではない。
///     ここを true にすると scope 限定 admin が全ライブラリ共有トークンを閲覧/削除できてしまう）。
///   - `inner == .libraries(...)` は `inner` の UUID 集合が `outer` の UUID 集合の部分集合なら true。
/// GrantScope に他の containment/allows ヘルパが無いため、ここに最小実装を追加する。
func grantScopeIsContained(_ inner: GrantScope, within outer: GrantScope) -> Bool {
    switch outer {
    case .all:
        return true
    case .libraries(let outerUUIDs):
        switch inner {
        case .all:
            return false
        case .libraries(let innerUUIDs):
            return Set(innerUUIDs).isSubset(of: Set(outerUUIDs))
        }
    }
}

/// HTTP サーバ本体。Router 構築と Application 生成を担う。
/// AppKit / ImageIO / PDFKit を import しないこと（Linux 移植規律・spec §3.2）。
public struct LibraryServerCore: Sendable {
    private static let backupLogger = Logger(subsystem: "app.shelfsmith.stacknest", category: "Backup")
    /// G23 (m4): サーバ構成の警告用（grant の読み書き経路の競合など）。
    private static let logger = Logger(subsystem: "app.shelfsmith.stacknest", category: "LibraryServerCore")
    /// G54-S3e: ログに出してよいエラーの要約（型・ドメイン・コードだけ）。
    /// `String(describing: error)` は関連値や userInfo のファイルパス（＝書庫の題名）を含みうるので使わない。
    static func diagnosticSummary(of error: any Error) -> String {
        let ns = error as NSError
        return "\(type(of: error)) \(ns.domain)#\(ns.code)"
    }
    public let config: LibraryServerConfig
    let dataSource: any LibraryServerDataSource
    /// ロック庫の短命トークン（メモリのみ・再起動で失効）。
    let tokenStore = LibraryTokenStore()
    /// G23 (#9/#10): イベントの購読（`GET /api/v1/events`）のクエリに載せる短命セッショントークン。
    let sessionTokenStore = SessionTokenStore()
    /// #2: ロック庫 unlock のブルートフォース抑止（ライブラリ単位の失敗回数＋ロックアウト）。
    public let unlockRateLimiter = UnlockRateLimiter()
    /// 本ごとの BookContent ハンドルキャッシュ（アーカイブ再オープン排除・spec §3.3）。
    /// G64: 足した拡張子の一覧は `config.userExtensions` から読む（init で作る）。
    let contentCache: BookContentCache
    /// G8a: ライブ同期の配信ハブ。/events が subscribe し、mutation が publish する。
    /// G23 (#15): 施錠庫のイベント粒度を落とすため、init で施錠判定クロージャを注入する。
    public let eventHub: EventHub
    /// ライブ同期の心拍の間隔。試験だけが変える。
    var eventHeartbeat: Duration = .seconds(5)
    /// G12b-3b: メンテナンスジョブ（メタ補完/表紙圧縮）の per-library レジストリ。
    /// SSE への配線は construction 時に同期的に行う（Codex review Important #1・詳細は
    /// MaintenanceJobRegistry.init のコメント参照）。
    public let maintenanceRegistry: MaintenanceJobRegistry
    /// G27b Codex 2nd review Fix3: 注入された registry（複数 core で共有されうる）と対になる
    /// fanout への購読ハンドル。self を解放するだけで自動的に購読解除される
    /// （`MaintenanceEventFanout.Subscription` のドキュメント参照）。自前で registry を
    /// 構築するケース（fanout 未注入）では常に nil。
    private let maintenanceEventSubscription: MaintenanceEventFanout.Subscription?
    /// 重い要求の順番待ちと上限の値。同じ DB を使う core には同じものを注入する（枠が口をまたいで 1 組になる）。
    /// 注入しなければ自前で作る。
    public let loadControl: RequestLoadControl
    /// G16 A3 セキュリティ修正: trash-undo のファイル移動元/移動先をサーバー側でのみ記録する
    /// （クライアント供給パスを信用しない。詳細は TrashRestoreTracker のドキュメントコメント）。
    let trashTracker = TrashRestoreTracker()
    /// G16 Codex High セキュリティ修正: restore がクライアント供給 path を無条件に信用しないための
    /// 土台（詳細は DeletedBookPathTracker のドキュメントコメント）。
    let deletedPathTracker = DeletedBookPathTracker()
    /// G16 Codex Medium 修正: PATCH の resolve→pre-image→updateBook を (uuid,bookID) 単位で直列化する
    /// （詳細は PerBookSerializer のドキュメントコメント）。
    let patchSerializer = PerBookSerializer()

    /// G27b 最終レビュー Fix2 → Codex 2nd review Fix3: `maintenanceRegistry` を外部から
    /// 注入できるようにする。
    ///
    /// 既定（nil）は従来どおり construction 時に自前で 1 個作り、このコア自身の `eventHub` へ
    /// 直接配線する（テストや単独起動ではこれでよい）。`maintenanceRegistry` を注入する場合は
    /// `maintenanceEventFanout` も併せて渡すこと ―― registry 自身のコールバックは
    /// construction 時点で固定されており（`SharedMaintenanceRegistry` 参照）、複数の
    /// `LibraryServerCore`（それぞれ別の `eventHub` を持つ）が同じ registry を共有する構成
    /// （`ServerController`＝ネットワーク共有と `LocalControlController`＝CLI/MCP・GUI が
    /// 同じ `SharedMaintenanceRegistry.shared` を注入する）では、registry のコールバックだけでは
    /// 「どの core の eventHub に配るか」を表現できない。`maintenanceEventFanout` を渡すと、
    /// このコアは自分の `eventHub` へ publish するクロージャを fanout に購読させる
    /// （`MaintenanceEventFanout` のドキュメント参照）。`maintenanceRegistry` はあるのに
    /// `maintenanceEventFanout` が無い場合は購読しない ―― 呼び出し側が SSE 配信を意図的に
    /// 望まないケース（例: fanout を持たない ad-hoc な registry を使うテスト）に対応するため、
    /// 既定を「配線しない」側に倒す。
    public init(config: LibraryServerConfig, dataSource: any LibraryServerDataSource,
                maintenanceRegistry: MaintenanceJobRegistry? = nil,
                maintenanceEventFanout: MaintenanceEventFanout? = nil,
                loadControl: RequestLoadControl? = nil) {
        // G60 v3（spec §5.8）: 中継は 127.0.0.1 の口（発行先 `.localEndpoint`）だけ。共有サーバに付けたら組み立てない。
        precondition(LibraryServerConfig.relayConfigurationIsValid(viewerRelay: config.viewerRelay,
                                                                  issuer: config.viewerTokenIssuer),
                     "viewerRelay requires viewerTokenIssuer == .localEndpoint")
        self.config = config
        self.dataSource = dataSource
        let loadControl = loadControl ?? RequestLoadControl()
        self.loadControl = loadControl
        self.contentCache = BookContentCache(ttlSeconds: 300, maxEntries: loadControl.limits.openBooks,
                                             userExtensions: config.userExtensions, makeContent: config.makeContent)
        // G23 (#15): 施錠庫の bookChanged は bookID を落として配信する（蔵書数の概算が漏れるため）。
        // G62（spec §6.2）: 施錠は DB から読む（スナップショットの isLocked に頼らない）。読めなければ施錠として扱う。
        // G62b: 配信していない書庫のイベントは送らない（`.unserved`）。判定は `LibraryResolver.resolve` と
        // 同じ `dataSource.servedLibraries()`（共有サーバは共有 ON の書庫、ローカル制御の口は開いている全書庫）。
        // 施錠の DB 読みは丸めが要る `bookChanged` のためだが、ほかのイベントでも 1 キーを読むだけなので分けない。
        self.eventHub = EventHub(libraryState: { [dataSource] uuid in
            guard let lib = await dataSource.servedLibraries().first(where: { $0.uuid == uuid }) else { return .unserved }
            do { return try lib.readLockCredential() != nil ? .locked : .unlocked } catch { return .locked }
        }, hidesLockedCounts: config.hidesLockedLibraryCounts, limits: loadControl.limits)
        if let maintenanceRegistry {
            self.maintenanceRegistry = maintenanceRegistry
            if let maintenanceEventFanout {
                // クロージャは `eventHub`（class/actor 参照）だけを捕捉する。`self` を捕捉すると
                // fanout が static シングルトンとして永続する限り struct 全体（この
                // Subscription プロパティを含む）を生かし続けてしまい、Subscription.deinit
                // による unsubscribe が永久に起きない循環になる（型のドキュメント参照）。
                let hub = self.eventHub
                // G55: 下の Task は発火させたリクエストの L10nLang.requestOverride を引き継ぐ。イベントには
                // 言語に依存しない値だけを載せ、ホスト向けの文言はリクエストのスコープの外で組むこと。
                self.maintenanceEventSubscription = maintenanceEventFanout.subscribe(
                    onProgress: { [hub] lib, job, done, total in
                        Task { await hub.publish(.maintenanceProgress(library: lib, job: job, done: done, total: total)) }
                    },
                    onFinished: { [hub] lib, job, outcome, count in
                        Task { await hub.publish(.maintenanceFinished(library: lib, job: job, outcome: outcome, count: count)) }
                        // 完了で一覧/表紙を 1 回更新（compress-covers は表紙が変わる）。
                        Task { await hub.publish(.structureChanged(library: lib)) }
                    }
                )
            } else {
                self.maintenanceEventSubscription = nil
            }
        } else {
            let eventHub = self.eventHub
            // G55: 下の Task は発火させたリクエストの言語を引き継ぐ（上と同じ注意）。
            self.maintenanceRegistry = MaintenanceJobRegistry(
                onProgress: { lib, job, done, total in
                    Task { await eventHub.publish(.maintenanceProgress(library: lib, job: job, done: done, total: total)) }
                },
                onFinished: { lib, job, outcome, count in
                    Task { await eventHub.publish(.maintenanceFinished(library: lib, job: job, outcome: outcome, count: count)) }
                    // 完了で一覧/表紙を 1 回更新（compress-covers は表紙が変わる）。
                    Task { await eventHub.publish(.structureChanged(library: lib)) }
                }
            )
            self.maintenanceEventSubscription = nil
        }
    }

    /// G8a: 本のメタデータ変更を App コールバック＋EventHub の両方へ通知する（progress は除外・呼出元判断）。
    private func notifyBookChanged(_ uuid: String, _ bookID: Int) {
        config.onBookChanged?(uuid, bookID)
        Task { await eventHub.publish(.bookChanged(library: uuid, bookID: bookID)) }
    }
    /// G8a: ライブラリ構造変更（追加/削除/relink 等）を App コールバック＋EventHub の両方へ通知する。
    private func notifyStructureChanged(_ uuid: String) {
        config.onLibraryStructureChanged?(uuid)
        Task { await eventHub.publish(.structureChanged(library: uuid)) }
    }
    /// G8a: ライブラリ設定変更（ラベル/スタンプ/watch/lock 等）を App コールバック＋EventHub の両方へ通知する。
    private func notifySettingsChanged(_ uuid: String) {
        config.onLibrarySettingsChanged?(uuid)
        Task { await eventHub.publish(.settingsChanged(library: uuid)) }
    }

    /// G27a Task6: DELETE lock 用の任意ボディを緩く読む。
    /// `request.decode(as:context:)` は空ボディを `DecodingError.dataCorrupted` → 400 に写像するため、
    /// そのまま使うと「ロックが無い庫への無ボディ DELETE」という既存の後方互換な呼び方まで壊れる。
    /// 空ボディは「現パスワード無し」（nil）として扱い、非空だが不正な JSON のときだけ 400 にする。
    /// 非空のボディは `Content-Type: application/json` を求める（違えば 415。空のボディは見ない）。
    private static func decodeOptionalLockRemoveBody(
        _ request: Request, context: LibraryRequestContext
    ) async throws -> String? {
        let buffer = try await request.body.collect(upTo: context.maxUploadSize)
        guard buffer.readableBytes > 0 else { return nil }
        try requireJSONContentType(request.headers)
        let data = Data(buffer.readableBytesView)
        do {
            return try JSONDecoder().decode(LockRemoveRequest.self, from: data).currentPassword
        } catch {
            throw HTTPError(.badRequest)
        }
    }

    /// パスワード違いの 403。ほかの理由の 403 と見分けられるよう、`X-StackNest-Refusal: password` を付ける。
    /// 照合して違ったときと、施錠の変更・解除で今のパスワードが送られていないときにだけ使う。
    private static var wrongPassword: HTTPError {
        HTTPError(.forbidden, headers: [.init("X-StackNest-Refusal")!: "password"])
    }

    /// 照合に失敗したときの 403。照らすパスワードがもう無い（施錠していない・書庫を閉じた）なら、パスワード違いとは言わない。
    private static func passwordCheckFailure(_ lib: ServedLibrary) -> HTTPError {
        lib.currentLockCredential() == nil ? HTTPError(.forbidden) : wrongPassword
    }

    /// 施錠の変更・解除で現パスワードを照合し、照合した credential 世代を返す。違えば 403（`X-StackNest-Refusal: password`）。
    /// 解錠と同じ試行の枠（書庫＋`libraryPrincipal`）で数え、締め出し中・同時の上限では 429＋`Retry-After`。
    /// 枠は照合の直後に返す（後に続く書き込みの成否は試行の数に関係しない）。
    /// 本文を読み、現パスワードが空でないことを確かめてから呼ぶ（本文の誤りと現パスワードなしは数えない）。
    private func verifyCurrentLockPassword(
        _ currentPassword: String, lib: ServedLibrary, context: LibraryRequestContext
    ) async throws -> String {
        let principal = context.libraryPrincipal
        switch await unlockRateLimiter.beginAttempt(lib.uuid, principal: principal) {
        case .lockedOut(let retryAfter), .tooManyConcurrent(let retryAfter):
            throw HTTPError(.tooManyRequests, headers: [.retryAfter: String(retryAfter)])
        case .granted:
            break
        }
        let verified = lib.verifiedCredential(for: currentPassword)
        await unlockRateLimiter.finishAttempt(lib.uuid, principal: principal, success: verified != nil)
        guard let verified else { throw Self.passwordCheckFailure(lib) }
        return verified
    }

    /// G27b Task5: full-scan 起動リクエストの mode 文字列を `FullScanMode` に写像する。
    /// 未知の値は 400 で拒否する（`.uncheckedOnly` へ黙って落とすと、CLI/MCP の指定ミスに
    /// 気づけないまま 31 時間の走査が始まってしまう）。
    private static func parseFullScanMode(_ raw: String) throws -> FullScanMode {
        switch raw {
        case "unchecked": return .uncheckedOnly
        case "all": return .all
        case "damaged": return .damagedOnly
        default: throw HTTPError(.badRequest, message: L10n.format("mode は unchecked/all/damaged のいずれかです（受信: %@）", raw))
        }
    }

    /// G16 Codex Medium: (libraryUUID, bookID) 単位で臨界区間を直列化するヘルパ。
    /// acquire → body 実行 → release を保証する（body が throw しても release は必ず呼ばれる。
    /// デッドロックしないよう、body の中で同じ key を再度 acquire してはいけない）。
    private func withBookPatchLock<T>(uuid: String, bookID: Int, _ body: () async throws -> T) async throws -> T {
        await patchSerializer.acquire(uuid: uuid, bookID: bookID)
        do {
            let result = try await body()
            await patchSerializer.release(uuid: uuid, bookID: bookID)
            return result
        } catch {
            await patchSerializer.release(uuid: uuid, bookID: bookID)
            throw error
        }
    }

    /// 書庫の走査を同時に 1 本だけ走らせる（重複と整合性を合わせて）。走っていれば待たせず 409 `scan_in_progress`。
    /// 印は `body` が成功しても投げても、応答を返す前に戻す。権限・書庫の解決は、呼ぶ前に済ませておく。
    private func withLibraryScan<T>(_ lib: ServedLibrary, _ body: () async throws -> T) async throws -> T {
        let scans = loadControl.scans
        guard await scans.begin(lib.uuid) else { throw limitError(.scanInProgress) }
        do {
            let result = try await body()
            await scans.end(lib.uuid)
            return result
        } catch {
            await scans.end(lib.uuid)
            throw error
        }
    }

    /// 順番待ちの枠を取って `body` を走らせる。`waitFrom`（既定は要求が届いた時刻）から `maxWait` のうちに
    /// 始められないか、待ちが多すぎれば 503 `busy`。待つ間の取り消しは `CancellationError` のまま投げる。
    /// 鍵・施錠・引数は、呼ぶ前に確かめておく。
    func queued<T: Sendable>(_ gate: FairWorkGate, lane: String, _ context: LibraryRequestContext,
                             waitFrom: ContinuousClock.Instant? = nil,
                             _ body: () async throws -> T) async throws -> T {
        let limits = loadControl.limits
        do {
            return try await gate.withSlot(lane: lane, principal: context.loadPrincipal,
                                           deadline: (waitFrom ?? context.receivedAt) + limits.maxWait, body)
        } catch is WorkGateBusy {
            throw limitError(.busy, retryAfter: limits.retryAfterSeconds)
        }
    }

    /// 書庫の検索を順番待ちに通し、枠を取った後に書庫を解決し直して `body` に渡す。
    /// 待つ間に閉じた（503）・配信をやめた（404）・施錠した（403）書庫を、空の成功や古い許可で返さないため。
    /// 通れない要求を並ばせないよう、呼ぶ側でも先に解決しておく（その書庫を `lib` に渡す）。
    private func queuedSearch<T: Sendable>(_ lib: ServedLibrary, _ resolver: LibraryResolver, _ request: Request,
                                           _ context: LibraryRequestContext,
                                           _ body: (ServedLibrary) throws -> T) async throws -> T {
        try await queued(loadControl.searches, lane: lib.uuid, context) {
            try body(try await resolver.resolveLibrary(request, context))
        }
    }

    /// 画像の処理（本を開く・取り出す・縮小する）を Mac 全体で 1 列の順番待ちに通し、枠を取った後に
    /// 書庫と本を解決し直して `body` に渡す。先に解決した行は待つ間に古くなるので、`body` は渡されたものだけを使う。
    /// 本は開いた後の読み出しでも走査するので、中身に触る所は全部 `body` に入れる。
    /// `body` の中で別の枠を待ってはいけない。通れない要求を並ばせないよう、呼ぶ側でも先に解決しておく。
    private func queuedImage<T: Sendable>(_ resolver: LibraryResolver, _ request: Request,
                                          _ context: LibraryRequestContext,
                                          waitFrom: ContinuousClock.Instant? = nil,
                                          _ body: (ServedLibrary, BookRow) async throws -> T) async throws -> T {
        try await queued(loadControl.images, lane: "images", context, waitFrom: waitFrom) {
            let (lib, row) = try await resolver.resolveBook(request, context)
            return try await body(lib, row)
        }
    }

    /// 受け取ったスマート棚の条件が多すぎれば 400 `too_many_conditions`。保存済みの条件には使わない。
    private func requireAcceptableConditionCount(_ conditions: SmartShelfConditions) throws {
        let limit = loadControl.limits.smartShelfRules
        if conditions.rules.count > limit { throw limitError(.tooManyConditions, limit: limit) }
    }

    /// 受け取った棚の題名が長すぎれば 400 `value_too_long`。
    private func requireAcceptableShelfTitle(_ title: String) throws {
        let limit = loadControl.limits.shortText
        if title.unicodeScalars.count > limit { throw limitError(.valueTooLong, limit: limit) }
    }

    public func buildApplication() -> some ApplicationProtocol {
        // G21 #6-2: 強制終了で残った実行時 temp を起動時に掃除する（24h TTL・best-effort）。
        // `buildApplication()` はテストからも ~90 箇所直接呼ばれるため、実サーバ起動経路が
        // 明示的に config.sweepRuntimeTempOnStartup = true を渡したときだけ実行する
        // （既定 false・詳細は LibraryServerConfig のコメント参照）。
        if config.sweepRuntimeTempOnStartup {
            TempSweeper.sweepRuntimeTemp()
        }
        let limits = loadControl.limits
        return Application(
            router: buildRouter(),
            // 応答中の接続（ライブ同期・長いダウンロード）は、無通信の時間に数えられない。
            // 送り残しが進まない接続は、応答中でも切る。ハンドラは接続ごとに作られる。
            server: .http1(configuration: .init(
                additionalChannelHandlers: [WriteStallHandler(timeout: TimeAmount(limits.writeStallTimeout))],
                idleTimeout: TimeAmount(limits.idleTimeout))),
            // 総数が満ちると、新しい接続は空くまで待つ。
            configuration: .init(address: .hostname(config.host, port: config.port),
                                 availableConnectionsDelegate: MaximumAvailableConnections(limits.maxConnections))
        )
    }

    /// G65（spec §6.1）: router を組む。試験が `routes` を列挙して openapi.yaml と突き合わせるために分けた。
    /// 振る舞いは buildApplication() の中にあったときと同じ。
    func buildRouter() -> Router<LibraryRequestContext> {
        let router = Router(context: LibraryRequestContext.self)
        // 大きい本体を区切って書く。全部の道と静的なファイルに掛けるため、いちばん外側に置く。
        router.add(middleware: ChunkedBodyMiddleware(chunkBytes: max(1, loadControl.limits.fileChunkBytes)))
        // 保護のヘッダは全応答（エラーを含む）に付けるため、どの道よりも外側に登録する。
        // API の説明（Redoc）の道だけ緩い CSP にする。
        router.add(middleware: SecurityHeadersMiddleware(
            relaxedPaths: config.apiOnly ? ["/docs", "/"] : ["/docs"]))
        // 口の門（相手のアドレス・authority・Origin・Sec-Fetch-Site）。保護のヘッダの次、ほかのどの道よりも前に置く。
        router.add(middleware: EndpointGateMiddleware(allowedAuthorities: config.allowedAuthorities,
                                                      tailscaleOnlyPeers: config.tailscaleOnlyPeers,
                                                      sharedHostNames: config.sharedHostNames))
        // G55: エラー文などの言語をリクエストの Accept-Language で決める（認証より前に置く）。
        router.add(middleware: LanguageMiddleware())
        // /server/info は認証不要（ペアリング前の到達性確認用）。
        let transcodes = config.transcoder.supportsScaling
        router.get("/api/v1/server/info") { _, _ in
            var caps = ServerCapabilities.inApp
            caps.transcode = transcodes
            return caps
        }
        // 外部ビューアの開き直し。券だけを自分で確かめるので、Bearer 認証の群の外に置く。
        // 127.0.0.1 の口（発行先 `.localEndpoint`）で、門が `Host` と `Origin` を確かめるときだけ生やす。
        if let endpoint = config.viewerReopen, config.viewerTokenIssuer == .localEndpoint,
           config.allowedAuthorities != nil {
            router.post("/api/v1/viewer/reopen") { request, context in
                try await ViewerReopenRoute.handle(request, context, endpoint: endpoint)
            }
        }
        // G23 (m4): grant の書き込み先。未指定なら従来どおり UserDefaults.standard を使う。
        let grantRepo: any GrantRepository = config.grantRepository ?? UserDefaultsGrantRepository()
        // 認証で使う grant の読み口。
        //
        // G23 Codex Medium #5: **repository が指定されていれば、read も write もそれ 1 本に統一する**。
        // 以前は `grantsProvider` を優先していたため、両方指定すると read は provider・write は
        // repository という split-brain 構成が作れた（CRUD が 200 を返しても認証や GET に反映されない）。
        // 両方指定は設定ミスなので、黙って一方を選ばず警告を出したうえで repository を採る。
        // どちらも無ければ旧来の token/editToken 直接照合へ落ちる（既存挙動）。
        if config.grantsProvider != nil && config.grantRepository != nil {
            Self.logger.warning("""
                grantsProvider と grantRepository の両方が指定されています。read/write が別経路になるのを\
                避けるため grantRepository を優先し、grantsProvider は無視します。
                """)
        }
        let effectiveGrantsProvider: (@Sendable () -> [Grant])? = {
            if config.grantRepository != nil { return { grantRepo.all() } }
            return config.grantsProvider
        }()
        // それ以外の API は Bearer トークン認証配下。
        let sessionTokenStore = self.sessionTokenStore
        let api = router.group("api/v1")
            .add(middleware: BearerAuthMiddleware(
                token: config.token, editToken: config.editToken, adminTier: config.adminTier,
                grantsProvider: effectiveGrantsProvider, sessionTokenStore: sessionTokenStore,
                // G60: 本専用トークンは /api/v1 の側でだけ受け付ける（/local には渡さない）。
                viewerTokens: config.viewerTokens, viewerTokenIssuer: config.viewerTokenIssuer,
                acceptsPrincipalTokens: config.acceptsPrincipalTokens,
                acceptsQueryCredential: config.acceptsQueryCredential))

        // G23 (#9/#10): 永続 grant token を URL に載せないため、短命セッショントークンへ交換する。
        // 発行は Authorization ヘッダでの認証を要求する（クエリ経由の発行は受け付けない）。
        api.post("session") { request, context in
            guard let header = request.headers[.authorization], header.hasPrefix("Bearer ") else {
                throw HTTPError(.unauthorized)
            }
            let grantToken = String(header.dropFirst("Bearer ".count))
            // Counted per connection grant (`legacy` for the fixed tokens).
            let session = await sessionTokenStore.issue(grantToken: grantToken, grantID: context.grantID)
            return SessionReply(sessionToken: session, expiresIn: SessionTokenStore.defaultTTLSeconds)
        }
        let dataSource = self.dataSource
        let tokenStore = self.tokenStore
        let unlockRateLimiter = self.unlockRateLimiter
        let resolver = LibraryResolver(dataSource: dataSource, tokenStore: tokenStore)
        // 提示トークンの tier（read/edit/admin）と role（互換）、スコープを返す（4.2b-3・B1・B2b）。
        let allowsPathOperations = config.allowsPathOperations
        api.get("me") { _, context in
            MeReply(tier: context.tier, scope: context.scope,
                    pathOperationsAllowed: allowsPathOperations())
        }
        // グラント CRUD（admin 専用）。鍵を返すのは作成の応答だけ（一覧・更新は鍵の欄を持たない DTO）。CRUD は GrantStore(UserDefaults.standard) を更新し、
        // 認証は grantsProvider が毎リクエスト GrantStore を参照するため即時反映される（C-③a）。
        api.get("grants") { _, context in
            try context.requireAdmin()
            // #3: scope 限定 admin には自分の scope に含まれる（⊆）grant のみを返す。
            // グローバル admin（scope == .all）は従来どおり全 grant を見る。
            // grant のソースは認証と同じ config.grantsProvider（本番は { GrantStore.list() }＝挙動同一）
            // を用い、CRUD と認証で参照元を一致させる（provider 未設定時のみ GrantStore へフォールバック）。
            return (effectiveGrantsProvider?() ?? grantRepo.all())
                .filter { grantScopeIsContained($0.scope, within: context.scope) }
                .map { GrantSummaryDTO(id: $0.id, label: $0.label, tier: $0.tier, scope: $0.scope) }
        }
        api.post("grants") { request, context in
            try context.requireAdmin()
            let req = try await request.decode(as: GrantCreateRequest.self, context: context)
            // Codex Critical: 作成する grant の scope/tier が呼出者の権限を超えてはならない。
            // これが無いと、庫限定 admin が `tier: admin, scope: all` の grant を発行して
            // 全ライブラリを掌握できる（#3 の一覧フィルタを迂回する権限昇格）。
            guard grantScopeIsContained(req.scope, within: context.scope) else {
                throw HTTPError(.forbidden)
            }
            guard req.tier <= context.tier else { throw HTTPError(.forbidden) }
            let g = Grant(id: UUID().uuidString, label: req.label,
                          token: ServerPreferences.generateToken(),
                          tier: req.tier, scope: req.scope, createdAt: Date())
            grantRepo.upsert(g)
            return GrantDTO(id: g.id, label: g.label, token: g.token, tier: g.tier, scope: g.scope)
        }
        api.patch("grants/:id") { request, context in
            try context.requireAdmin()
            let id = try context.parameters.require("id")
            // 本文を先に読み切り、grant の確かめと変更は repository の錠の中でまとめて行う。
            // 読んでいる間に消された grant は錠の中で見つからず 404 になり、作り直されない。
            let req = try await request.decode(as: GrantUpdateRequest.self, context: context)
            // Codex Critical: 更新「後」の scope/tier も呼出者の権限内でなければならない
            // （対象 grant が scope 内でも、`.all` や別ライブラリへ広げれば昇格になるため）。
            let updated = try grantRepo.update(id: id) { g in
                // #3: scope 外の grant は 404（存在の有無を漏らさない・GET 一覧と同じ containment）。
                guard grantScopeIsContained(g.scope, within: context.scope) else {
                    throw HTTPError(.notFound)
                }
                if let s = req.scope {
                    guard grantScopeIsContained(s, within: context.scope) else { throw HTTPError(.forbidden) }
                }
                if let t = req.tier {
                    guard t <= context.tier else { throw HTTPError(.forbidden) }
                }
                if let l = req.label { g.label = l }
                if let t = req.tier  { g.tier  = t }
                if let s = req.scope { g.scope = s }
            }
            guard let g = updated else { throw HTTPError(.notFound) }
            return GrantSummaryDTO(id: g.id, label: g.label, tier: g.tier, scope: g.scope)
        }
        api.delete("grants/:id") { _, context in
            try context.requireAdmin()
            let id = try context.parameters.require("id")
            guard let g = (effectiveGrantsProvider?() ?? grantRepo.all()).first(where: { $0.id == id }) else {
                throw HTTPError(.notFound)
            }
            // #3: scope 外の grant は 404（GET/PATCH と同じ containment。存在の有無を漏らさない）。
            guard grantScopeIsContained(g.scope, within: context.scope) else {
                throw HTTPError(.notFound)
            }
            grantRepo.delete(id: id)
            return HTTPResponse.Status.noContent
        }
        let hidesLockedLibraryCounts = config.hidesLockedLibraryCounts
        api.get("libraries") { _, context in
            let libs = await dataSource.servedLibraries().filter { context.scope.allows($0.uuid) }
            return libs.map { lib in
                // G62（spec §6.2）: 施錠は DB から読む。読めなければ施錠として扱う。
                let locked: Bool
                do { locked = try lib.readLockCredential() != nil } catch { locked = true }
                // 施錠が掛かっている書庫の数は、数を出さない口では 0（解錠の鍵があっても）。
                // `bookCount` は省略しない（古いクライアントは省略できない Int として読む）。
                let count = (locked && hidesLockedLibraryCounts) ? 0 : ((try? lib.db.fetchBookCount()) ?? 0)
                return LibraryDTO(id: lib.uuid, name: lib.name, locked: locked, bookCount: count)
            }
        }
        // ロック庫の解錠: パスワード照合に成功したら短命ライブラリトークンを発行。
        // 注意: Body/Reply はファイルスコープに置く（クロージャ内ローカル型を戻り値にすると
        // swiftc の ASTMangler が無限再帰でクラッシュするため）。
        api.post("libraries/:lib/unlock") { request, context in
            let uuid = try context.parameters.require("lib")
            // #2a: scope 外のライブラリは 404（/libraries 一覧・resolver と同じ写像）。
            // .forbidden ではなく .notFound にすることで、scope 外の grant に対して
            // 「その uuid のライブラリが存在するかどうか」自体を漏らさない（existence oracle 防止）。
            guard context.scope.allows(uuid) else { throw HTTPError(.notFound) }
            guard let lib = await dataSource.servedLibraries().first(where: { $0.uuid == uuid }) else {
                throw HTTPError(.notFound)
            }
            // G62（spec §6.9・Q6）: 施錠の状態を DB から読めない（書庫を閉じた直後）なら 503。
            // 照合（`verifiedCredential`）は閉じた DB で nil を返し、パスワード違いの 403 に化けるので、その前に確かめる。
            // 試行の枠を取る前に置く（閉じかけの書庫への要求で枠を使わず、失敗としても数えない）。
            _ = try lib.lockCredentialOrUnavailable()
            // #2: ブルートフォース抑止。連続失敗が閾値超なら一定時間 429 で拒否する。
            // G23 (M3): 数える単位は library＋principal。library 単体だと、閲覧トークンを渡した
            // 相手が失敗を繰り返すだけで正当な所有者を締め出せてしまう。
            //
            // G23 Codex High #2: 判定と枠の確保を **actor 内で原子的に**行う。以前は判定と
            // 失敗記録の間に PBKDF2 検証（actor 外・意図的に重い）が挟まっており、同時要求が
            // すべて記録前のゲートを通過できた（レート制限の迂回＋CPU 枯渇）。
            let principal = context.libraryPrincipal
            switch await unlockRateLimiter.beginAttempt(uuid, principal: principal) {
            case .lockedOut(let retryAfter), .tooManyConcurrent(let retryAfter):
                throw HTTPError(.tooManyRequests, headers: [.retryAfter: String(retryAfter)])
            case .granted:
                break
            }
            // 枠を取ったら、どの経路で抜けても必ず返す。
            let body: UnlockRequestBody
            do {
                body = try await request.decode(as: UnlockRequestBody.self, context: context)
            } catch {
                // 本文不正は試行として数えない。枠だけ返し、それまでの失敗の数と締め出しは残す。
                await unlockRateLimiter.releaseAttempt(uuid, principal: principal)
                throw error
            }
            // G25d: 照合した credential 世代を受け取り、その世代にトークンを束縛する。
            let credential = lib.verifiedCredential(for: body.password)
            await unlockRateLimiter.finishAttempt(uuid, principal: principal, success: credential != nil)
            guard let credential else { throw Self.passwordCheckFailure(lib) }
            // 鍵は解錠した主体（grant・固定トークンは鍵ごと）に結び付ける。別の主体の接続では施錠の 403 になる。
            let issued = await tokenStore.issueToken(for: uuid, credential: credential, principal: principal)
            return UnlockReply(libraryToken: issued)
        }
        // books 一覧（ページング・検索・ソート・進行状況・scope/filter/browse）。ロック庫は X-Library-Token 必須。
        api.get("libraries/:lib/books") { [self] request, context in
            let lib = try await resolver.resolveLibrary(request, context)
            let qp = request.uri.queryParameters
            let sortRaw = qp.get("sort") ?? "title"
            guard let sort = BookSortKey(rawValue: sortRaw) else { throw HTTPError(.badRequest) }
            // order は明示時のみ尊重。不正値（asc/desc 以外）は 400。
            let order: SortOrder
            if let orderRaw = qp.get("order") {
                guard let o = SortOrder(rawValue: orderRaw) else { throw HTTPError(.badRequest) }
                order = o
            } else {
                order = sort.defaultOrder
            }
            // ?filter=<URL-encoded JSON FilterState> — decode or use empty default.
            let filter = try decodeFilterState(from: qp.get("filter"), limits: loadControl.limits)
            // ?browse=<URL-encoded JSON [[column,value]]> — 不正列名は 400（SQL injection 防御）。
            let browse = try decodeBrowseConstraintsValidated(from: qp.get("browse"), limits: loadControl.limits)
            // ?fields=genre,neta,... — 応答に追加する任意フィールド（許可外は無視）。
            let allowedFields: Set<String> = ["genre", "neta", "keywordA", "keywordB", "keywordC", "memo"]
            let extraFields = Set((qp.get("fields") ?? "")
                .split(separator: ",").map(String.init)).intersection(allowedFields)
            let query = BooksQuery(
                q: qp.get("q"),
                sort: sort,
                order: order,
                // #5: page はオーバーフロー防御のため maxSafeBooksPage で上限クランプする
                // （実データの total は遥かに小さいため、正当な page 値の挙動は変わらない）。
                page: min(maxSafeBooksPage, max(1, qp.get("page", as: Int.self) ?? 1)),
                per: min(500, max(1, qp.get("per", as: Int.self) ?? 100)),
                scope: decodeSidebarScope(scope: qp.get("scope"), scopeId: qp.get("scopeId", as: Int64.self), recentDays: qp.get("recentDays", as: Int.self)),
                filter: filter,
                browse: browse,
                extraFields: extraFields,
                // G76（spec §4.4）: path: の正規表現は admin の tier だけ（read・edit は 400 path_not_allowed）。
                allowsPathSearch: context.tier >= .admin
            )
            try mappingSearchQueryErrors {
                try Database.validateSearchQuery(query.q ?? "", allowsPathSearch: query.allowsPathSearch)
            }
            // 引数はここまでに確かめ終える（断る要求を並ばせない）。DB を読む部分だけを順番待ちに通す。
            return try await queuedSearch(lib, resolver, request, context) { lib in
                try mappingSearchQueryErrors { try query.run(on: lib) }
            }
        }
        // 棚一覧（ユーザー棚・スマート棚）。ロック庫は X-Library-Token 必須。
        api.get("libraries/:lib/shelves") { [self] request, context in
            let lib = try await resolver.resolveLibrary(request, context)
            // 件数はスマート棚の条件の評価を含むので、棚ごとではなく全体を 1 件として順番待ちに通す。
            return try await queuedSearch(lib, resolver, request, context) { lib in
                let rows = try lib.db.fetchAllShelves()
                // G13/F1: リモートサイドバー件数。その棚を開いたときの一覧の冊数を、行を読まずに数える。
                return rows.map { row in
                    let scope: SidebarScope = row.isSmart
                        ? .smartShelf(playlistID: row.id)
                        : (row.kind == "favorites" ? .favorites(playlistID: row.id) : .shelf(playlistID: row.id))
                    let count = (try? lib.db.countBooks(sidebarScope: scope)) ?? 0
                    return ShelfDTO(id: row.id, title: row.title, kind: row.kind, isSmart: row.isSmart, bookCount: count)
                }
            }
        }
        // A1: 棚の作成（RW・手動 or スマート）。
        api.post("libraries/:lib/shelves") { [self] request, context in
            try context.requireEdit()
            let lib = try await resolver.resolveLibrary(request, context)
            let body = try await request.decode(as: ShelfCreateRequest.self, context: context)
            try requireAcceptableShelfTitle(body.title)
            let maxShelves = loadControl.limits.shelvesPerLibrary
            let newID: Int64
            do {
                if body.isSmart {
                    guard let conditions = body.conditions else { throw HTTPError(.badRequest) }
                    try requireAcceptableConditionCount(conditions)
                    newID = try lib.db.createSmartShelf(title: body.title, conditions: conditions, maxShelves: maxShelves)
                } else {
                    if body.conditions != nil { throw HTTPError(.conflict) }
                    newID = try lib.db.createUserShelf(title: body.title, maxShelves: maxShelves)
                }
            } catch ShelfLimitError.tooMany {
                throw limitError(.tooManyShelves, limit: maxShelves)
            }
            self.notifySettingsChanged(lib.uuid)
            let row = try lib.db.fetchAllShelves().first(where: { $0.id == newID })
            return row.map { ShelfDTO(id: $0.id, title: $0.title, kind: $0.kind, isSmart: $0.isSmart) }
                ?? ShelfDTO(id: newID, title: body.title, kind: "user", isSmart: body.isSmart)
        }
        // A1: 棚の更新（RW・改名＋スマート条件更新）。
        api.patch("libraries/:lib/shelves/:id") { [self] request, context in
            try context.requireEdit()
            let shelfID = try context.parameters.require("id", as: Int64.self)
            let lib = try await resolver.resolveLibrary(request, context)
            guard let row = try lib.db.fetchAllShelves().first(where: { $0.id == shelfID }) else { throw HTTPError(.notFound) }
            let body = try await request.decode(as: ShelfUpdateRequest.self, context: context)
            // 先に全ガードを検証（partial-write 防止）。
            if body.conditions != nil, !row.isSmart { throw HTTPError(.conflict) }
            if body.title != nil, row.kind == "favorites" { throw HTTPError(.conflict) }
            if let conditions = body.conditions { try requireAcceptableConditionCount(conditions) }
            if let title = body.title { try requireAcceptableShelfTitle(title) }
            var changed = false
            if let conditions = body.conditions {
                try lib.db.updateSmartShelfConditions(id: shelfID, conditions: conditions)
                changed = true
            }
            if let title = body.title {
                try lib.db.renameShelf(id: shelfID, title: title)
                changed = true
            }
            if changed { self.notifySettingsChanged(lib.uuid) }
            let updated = try lib.db.fetchAllShelves().first(where: { $0.id == shelfID })
            return updated.map { ShelfDTO(id: $0.id, title: $0.title, kind: $0.kind, isSmart: $0.isSmart) }
                ?? ShelfDTO(id: shelfID, title: body.title ?? row.title, kind: row.kind, isSmart: row.isSmart)
        }
        // A1: 棚の削除（RW・お気に入り棚は 409 で保護）。
        api.delete("libraries/:lib/shelves/:id") { [self] request, context in
            try context.requireEdit()
            let shelfID = try context.parameters.require("id", as: Int64.self)
            let lib = try await resolver.resolveLibrary(request, context)
            guard let row = try lib.db.fetchAllShelves().first(where: { $0.id == shelfID }) else { throw HTTPError(.notFound) }
            if row.kind == "favorites" { throw HTTPError(.conflict) }
            try lib.db.deleteShelf(id: shelfID)
            self.notifySettingsChanged(lib.uuid)
            return Response(status: .noContent)
        }
        // A1: スマート棚の条件取得（read）。
        api.get("libraries/:lib/shelves/:id/conditions") { request, context in
            let shelfID = try context.parameters.require("id", as: Int64.self)
            let lib = try await resolver.resolveLibrary(request, context)
            guard let row = try lib.db.fetchAllShelves().first(where: { $0.id == shelfID }) else { throw HTTPError(.notFound) }
            guard row.isSmart else { throw HTTPError(.conflict) }
            guard let conditions = try lib.db.fetchSmartShelfConditions(id: shelfID) else { throw HTTPError(.notFound) }
            return conditions
        }
        // A1: スマート棚の条件更新（RW）。
        api.put("libraries/:lib/shelves/:id/conditions") { [self] request, context in
            try context.requireEdit()
            let shelfID = try context.parameters.require("id", as: Int64.self)
            let lib = try await resolver.resolveLibrary(request, context)
            guard let row = try lib.db.fetchAllShelves().first(where: { $0.id == shelfID }) else { throw HTTPError(.notFound) }
            guard row.isSmart else { throw HTTPError(.conflict) }
            let conditions = try await request.decode(as: SmartShelfConditions.self, context: context)
            try requireAcceptableConditionCount(conditions)
            try lib.db.updateSmartShelfConditions(id: shelfID, conditions: conditions)
            self.notifySettingsChanged(lib.uuid)
            return conditions
        }
        // A1: 手動棚への所属追加（RW・スマート棚は 409）。
        api.post("libraries/:lib/shelves/:id/books") { [self] request, context in
            try context.requireEdit()
            let shelfID = try context.parameters.require("id", as: Int64.self)
            let lib = try await resolver.resolveLibrary(request, context)
            guard let row = try lib.db.fetchAllShelves().first(where: { $0.id == shelfID }) else { throw HTTPError(.notFound) }
            guard !row.isSmart else { throw HTTPError(.conflict) }
            let body = try await request.decode(as: ShelfBooksRequest.self, context: context)
            try lib.db.appendBooksToShelf(playlistID: shelfID, bookIDs: body.bookIDs)
            self.notifyStructureChanged(lib.uuid)
            return Response(status: .noContent)
        }
        // A1: 手動棚からの所属除去（RW・スマート棚は 409）。
        api.delete("libraries/:lib/shelves/:id/books") { [self] request, context in
            try context.requireEdit()
            let shelfID = try context.parameters.require("id", as: Int64.self)
            let lib = try await resolver.resolveLibrary(request, context)
            guard let row = try lib.db.fetchAllShelves().first(where: { $0.id == shelfID }) else { throw HTTPError(.notFound) }
            guard !row.isSmart else { throw HTTPError(.conflict) }
            let body = try await request.decode(as: ShelfBooksRequest.self, context: context)
            try lib.db.removeBooksFromShelf(playlistID: shelfID, bookIDs: body.bookIDs)
            self.notifyStructureChanged(lib.uuid)
            return Response(status: .noContent)
        }
        // ファセット（列の distinct 値リスト）。ロック庫は X-Library-Token 必須。
        api.get("libraries/:lib/facets/:field") { [self] request, context in
            let lib = try await resolver.resolveLibrary(request, context)
            let field = try context.parameters.require("field")
            guard allowedFacetColumns.contains(field) else { throw HTTPError(.badRequest) }
            let qp = request.uri.queryParameters
            let filter = try decodeFilterState(from: qp.get("filter"), limits: loadControl.limits)
            let browse = try decodeBrowseConstraintsValidated(from: qp.get("browse"), limits: loadControl.limits)
            let scope = decodeSidebarScope(scope: qp.get("scope"), scopeId: qp.get("scopeId", as: Int64.self), recentDays: qp.get("recentDays", as: Int.self))
            // G76（spec §4.9）: ファセットも一覧と同じ解釈・同じ path: の制限（read で path を探らせない）。
            let query = qp.get("q") ?? ""
            let allowsPathSearch = context.tier >= .admin
            try mappingSearchQueryErrors {
                try Database.validateSearchQuery(query, allowsPathSearch: allowsPathSearch)
            }
            return try await queuedSearch(lib, resolver, request, context) { lib in
                try mappingSearchQueryErrors {
                    try lib.db.distinctValues(
                        forColumn: field,
                        query: query,
                        sidebarScope: scope,
                        filter: filter,
                        browserConstraints: browse.map { (column: $0.0, value: $0.1) },
                        allowsPathSearch: allowsPathSearch
                    )
                }
            }
        }
        // BookRow → BookDetailDTO 変換ヘルパ（/detail と PATCH エンドポイントで共用）。
        // G16 A2: previous は PATCH エンドポイント限定（それ以外の呼び出しは省略=nil のまま）。
        // G81: path は 127.0.0.1 の口（ローカル制御）の admin にだけ載せる（MCP がゴミ箱へ送る前に本の場所を確かめるため）。
        // 共有の口では tier にかかわらず載せない。
        let localControlRevealsPath = config.enableLocalLibraryControl
        @Sendable func revealsBookPath(_ context: LibraryRequestContext) -> Bool {
            localControlRevealsPath && context.tier >= .admin
        }
        @Sendable func makeBookDetailDTO(from row: BookRow, revealPath: Bool, lastPage: Int? = nil, epubLocator: EPUBLocatorDTO? = nil, previous: BookPatchDTO? = nil) -> BookDetailDTO {
            BookDetailDTO(
                id: row.id, title: row.title, author: row.author, genre: row.genre,
                path: revealPath ? row.path : nil,
                dateAdded: row.dateAdded, playDate: row.playDate, bookType: row.bookType,
                fileType: row.fileType, pages: row.pages, lastPage: lastPage,
                epubLocator: epubLocator,
                rating: row.rating, unseen: row.unseen,
                keywordA: row.keywordA, keywordB: row.keywordB, keywordC: row.keywordC,
                neta: row.neta, memo: row.memo, series: row.series, volume: row.volume,
                coverImageName: row.coverImageName,
                coverCropRectJSON: row.coverCropRect.map(BookRow.encodeCoverCropRect),
                pageDirection: row.pageDirection.map { directionString($0) },
                // 4.2c-6b: 拡張子はリモートの「ファイル形式」表示に使う（path を返すのはローカル制御の口の admin だけで、共有の口では返さない）。
                fileExtension: row.path.map { ($0 as NSString).pathExtension.lowercased() },
                // G12b-3a Task 6: 表示用の basename（フルパスは上の path に、ローカル制御の口の admin にだけ載る）。
                filename: row.path.map { ($0 as NSString).lastPathComponent },
                previous: previous
            )
        }

        // G12b-3c S5: BookRow ⇄ BookRestoreDTO 変換ヘルパ（DELETE 応答／POST books/restore の body で共用）。
        // coverCropRect は x/y/w/h、pageDirection は directionString(_:) と同じ "ltr"/"rtl" 文字列、
        // Date は epoch 秒に写像する（LibraryRequestContext の .iso8601 デコーダ/エンコーダの影響を受けないため）。
        // path は revealPath のときだけ載せる（ホストの上の本の場所は admin にだけ返す）。
        @Sendable func makeBookRestoreDTO(row: BookRow, hasCover: Bool, revealPath: Bool) -> BookRestoreDTO {
            BookRestoreDTO(
                id: row.id, title: row.title, author: row.author, genre: row.genre,
                path: revealPath ? row.path : nil,
                dateAdded: row.dateAdded.timeIntervalSince1970,
                playDate: row.playDate?.timeIntervalSince1970,
                bookType: row.bookType, fileType: row.fileType, pages: row.pages,
                rating: row.rating, unseen: row.unseen,
                keywordA: row.keywordA, keywordB: row.keywordB, keywordC: row.keywordC,
                neta: row.neta, memo: row.memo, series: row.series, volume: row.volume,
                coverImageName: row.coverImageName,
                coverCropX: row.coverCropRect.map { Double($0.origin.x) },
                coverCropY: row.coverCropRect.map { Double($0.origin.y) },
                coverCropW: row.coverCropRect.map { Double($0.size.width) },
                coverCropH: row.coverCropRect.map { Double($0.size.height) },
                pageDirection: row.pageDirection.map { directionString($0) },
                contentHash: row.contentHash, fileSize: row.fileSize, fileMtime: row.fileMtime,
                hasCover: hasCover
            )
        }
        // BookRestoreDTO → BookRow 逆変換（POST books/restore の各要素を Database.restoreBook に渡す前段）。
        @Sendable func bookRow(from dto: BookRestoreDTO) -> BookRow {
            let crop: CGRect?
            if let x = dto.coverCropX, let y = dto.coverCropY, let w = dto.coverCropW, let h = dto.coverCropH {
                crop = CGRect(x: x, y: y, width: w, height: h)
            } else {
                crop = nil
            }
            let direction: PageDirection?
            switch dto.pageDirection {
            case "rtl": direction = .rightToLeft
            case "ltr": direction = .leftToRight
            default: direction = nil
            }
            return BookRow(
                id: dto.id, title: dto.title, author: dto.author, genre: dto.genre, path: dto.path,
                dateAdded: Date(timeIntervalSince1970: dto.dateAdded),
                playDate: dto.playDate.map { Date(timeIntervalSince1970: $0) },
                bookType: dto.bookType, fileType: dto.fileType, pages: dto.pages,
                rating: dto.rating, unseen: dto.unseen,
                keywordA: dto.keywordA, keywordB: dto.keywordB, keywordC: dto.keywordC,
                neta: dto.neta, memo: dto.memo, series: dto.series, volume: dto.volume,
                coverImageName: dto.coverImageName, coverCropRect: crop, pageDirection: direction,
                contentHash: dto.contentHash, fileSize: dto.fileSize, fileMtime: dto.fileMtime
            )
        }

        // 再リンクと、サーバの記録が無い復元で使う「許可ルート」。本はローカルの任意の場所から
        // 取り込めるので、このライブラリが実際に参照しているディレクトリを集める:
        //   1. 監視フォルダの各パス（watched_folders 設定）
        //   2. 本（対象の本を含む全冊）の実体（`BookFileGuard.existingResolvedEntry`＝OS が保存した綴り全体を
        //      解けたときの realpath）の親ディレクトリ。保存した綴りの親ではない（最後の構成要素がリンクでも、
        //      ルートはリンクの先の親になる）。ファイルが無い本（先の無いリンクを含む）はルートにしない。
        // バンドルは入れない（パッケージの中は `BookFileGuard` が名指しで断る）。
        // 判定は `BookFileGuard.relinkTargetIsAcceptable` / `restorePathIsAcceptable`（ルートより真に下）。
        @Sendable func allowedRestoreRoots(lib: ServedLibrary) -> [String] {
            var roots: [String] = []
            roots.append(contentsOf: Self.storedWatchedFolders(lib: lib).map(\.path))
            let bookDirs = ((try? lib.db.fetchAllBooks()) ?? []).compactMap { $0.path }
                .compactMap { BookFileGuard.existingResolvedEntry($0)?.deletingLastPathComponent().path }
            roots.append(contentsOf: bookDirs)
            return roots
        }

        // BookRow → BookListItemDTO 変換ヘルパ（adjacent / duplicate scan 等で共用）。
        // lastPage は DB アクセスが必要なため nil 固定。呼び出し側で .withLastPage(...) を付与する。
        @Sendable func makeBookListItemDTO(from row: BookRow) -> BookListItemDTO {
            BookListItemDTO(
                id: row.id, title: row.title, author: row.author,
                series: row.series, volume: row.volume,
                rating: row.rating, unseen: row.unseen, bookType: row.bookType,
                pages: row.pages,
                lastPage: nil,
                lastReadAt: nil,
                dateAdded: row.dateAdded,
                hasCover: false, coverVersion: nil,
                filename: row.path.map { ($0 as NSString).lastPathComponent }
            )
        }

        // 書籍詳細（フル BookRow の全フィールドを BookDetailDTO として返す）。ロック庫は X-Library-Token 必須。
        api.get("libraries/:lib/books/:id/detail") { request, context in
            let (lib, row) = try await resolver.resolveBook(request, context)
            let viewerState = try? lib.db.loadViewerState(bookID: row.id)
            let epubLocator = viewerState?.epubLocatorJSON
                .flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONDecoder().decode(EPUBLocatorDTO.self, from: $0) }
            return makeBookDetailDTO(from: row, revealPath: revealsBookPath(context),
                                     lastPage: viewerState?.lastPage, epubLocator: epubLocator)
        }
        // 書籍メタデータ更新（RW トークン専用・表紙フィールドは対象外）。
        // role=write でなければ 403、resolve で 404/401 を返す既存ルーティングを再利用。
        api.patch("libraries/:lib/books/:id") { [self] request, context in
            try context.requireEdit()
            let (lib, row0) = try await resolver.resolveBook(request, context)
            let dto = try await request.decode(as: BookPatchDTO.self, context: context)
            var patch = BookPatch()
            patch.title = dto.title
            patch.author = dto.author
            patch.genre = dto.genre
            patch.neta = dto.neta
            patch.memo = dto.memo
            patch.keywordA = dto.keywordA
            patch.keywordB = dto.keywordB
            patch.keywordC = dto.keywordC
            patch.rating = dto.rating
            patch.unseen = dto.unseen
            patch.series = dto.series
            patch.volume = dto.volume
            patch.bookType = dto.bookType
            patch.pageDirection = dto.pageDirection.flatMap { s -> PageDirection? in
                switch s {
                case "rtl": return .rightToLeft
                case "ltr": return .leftToRight
                default: return nil
                }
            }
            patch.clearSeries = dto.clearSeries
            patch.clearVolume = dto.clearVolume
            patch.clearPageDirection = dto.clearPageDirection
            // G16 Codex Medium: resolve→pre-image→updateBook の臨界区間を (uuid,bookID) 単位で
            // 直列化する。resolveBook で読んだ row0 はロック取得前の値なので pre-image には使わず、
            // ロックを取った後で本を読み直した row を使う（同じ本への同時 PATCH が同じ古い
            // pre-image を握ったまま片方が他方の編集結果を undo で巻き戻すのを防ぐ。別の本への
            // PATCH は並行のまま）。
            return try await self.withBookPatchLock(uuid: lib.uuid, bookID: row0.id) {
                guard let row = try lib.db.fetchBook(id: row0.id) else { throw HTTPError(.notFound) }
                let limits = loadControl.limits
                if let limit = try lib.db.exceededTextLimit(
                    for: patch, current: row, limits: BookTextLimits(short: limits.shortText, memo: limits.memoText)) {
                    throw limitError(.valueTooLong, limit: limit)
                }
                // G16 A2: DB 更新前に、今回リクエストで変更対象になったフィールドだけを
                // pre-image として集める。クライアントはこれで undo の逆パッチを
                // キャッシュ非依存に組み立てられる。
                var previous = BookPatchDTO()
                if dto.title != nil { previous.title = row.title }
                if dto.author != nil { previous.author = row.author }
                if dto.genre != nil { previous.genre = row.genre }
                if dto.neta != nil { previous.neta = row.neta }
                if dto.memo != nil { previous.memo = row.memo }
                if dto.keywordA != nil { previous.keywordA = row.keywordA }
                if dto.keywordB != nil { previous.keywordB = row.keywordB }
                if dto.keywordC != nil { previous.keywordC = row.keywordC }
                if dto.rating != nil { previous.rating = row.rating }
                if dto.unseen != nil { previous.unseen = row.unseen }
                if dto.series != nil || dto.clearSeries { previous.series = row.series }
                if dto.volume != nil || dto.clearVolume { previous.volume = row.volume }
                if dto.bookType != nil { previous.bookType = row.bookType }
                if dto.pageDirection != nil || dto.clearPageDirection {
                    previous.pageDirection = row.pageDirection.map { directionString($0) }
                }
                try lib.db.updateBook(id: row.id, patch: patch)
                self.notifyBookChanged(lib.uuid, row.id)
                let updated = (try? lib.db.fetchBook(id: row.id)) ?? row
                return makeBookDetailDTO(from: updated, revealPath: revealsBookPath(context), previous: previous)
            }
        }
        // 4.2c-6a: スタンプ定義の取得（R）。配信バンドル設定DB の stamp_definitions を返す。
        api.get("libraries/:lib/stamp-definitions") { request, context in
            let lib = try await resolver.resolveLibrary(request, context)
            let json = (try? lib.db.getLibrarySetting(key: "stamp_definitions")) ?? nil
            let map: [String: [String]] = json
                .flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONDecoder().decode([String: [String]].self, from: $0) } ?? [:]
            return StampDefinitionsDTO(definitions: map)
        }
        // 4.2c-6a: スタンプ定義の置換（RW）。許可カラムのみ採用しマップ全体を保存。
        api.put("libraries/:lib/stamp-definitions") { [self] request, context in
            try context.requireEdit()
            let lib = try await resolver.resolveLibrary(request, context)
            let dto = try await request.decode(as: StampDefinitionsDTO.self, context: context)
            let allowed: Set<String> = ["genre", "neta", "keyword_a", "keyword_b", "keyword_c"]
            let filtered = dto.definitions.filter { allowed.contains($0.key) }
            let data = try JSONEncoder().encode(filtered)
            try lib.db.setLibrarySetting(key: "stamp_definitions", value: String(decoding: data, as: UTF8.self))
            // ローカル(同バンドルを開いている AppState)のインメモリ設定を再読込させる（C1' ライブ反映）。
            self.notifySettingsChanged(lib.uuid)
            return StampDefinitionsDTO(definitions: filtered)
        }
        // 4.2c-6a: 一括スタンプ適用（RW・append/clear をサーバ側で MultiValueParser/clearBookField）。
        api.post("libraries/:lib/books/stamp") { [self] request, context in
            try context.requireEdit()
            let lib = try await resolver.resolveLibrary(request, context)
            let body = try await request.decode(as: StampApplyRequest.self, context: context)
            let updated: Int
            do {
                updated = try applyStampToBooks(db: lib.db, field: body.field, value: body.value,
                                                clear: body.clear ?? false, bookIDs: body.bookIDs,
                                                maxLength: loadControl.limits.shortText)
            } catch StampApplyError.valueTooLong(let limit) {
                throw limitError(.valueTooLong, limit: limit)
            } catch is StampApplyError {
                throw HTTPError(.badRequest)
            }
            for id in body.bookIDs { self.notifyBookChanged(lib.uuid, id) }
            return StampApplyReply(updated: updated)
        }
        // 4.2d-2: ローカルパスのファイルをライブラリに追加（in-place・admin）。
        api.post("libraries/:lib/books") { [self, config] request, context in
            try context.requireAdmin()
            let lib = try await resolver.resolveLibrary(request, context)
            guard config.allowsPathOperations() else { throw Self.pathOperationsDisabled() }
            let body = try await request.decode(as: AddBooksRequestDTO.self, context: context)
            let raw = FilenameFormatResolver.resolveRaw(database: lib.db, presetID: body.presetID)
            let format = (try? FilenameFormat(raw: raw)) ?? (try! FilenameFormat(raw: "@title"))
            let importer = BookImporter(database: lib.db, bundleURL: lib.bundleURL, format: format)
            let urls = body.paths.map { URL(fileURLWithPath: $0) }
            // A2: 取り込み設定は per-library override ?? グローバル既定をリクエスト時に解決する
            // （config の起動時スナップショットではなく、リモート設定変更を即時反映するため）。
            let acOverride = ((try? lib.db.getLibrarySetting(key: ImportDefaults.libAutoClassifyKey)) ?? nil).map { $0 == "1" || $0 == "true" }
            let thOverride = ((try? lib.db.getLibrarySetting(key: ImportDefaults.libThickThresholdKey)) ?? nil).flatMap { Int($0) }
            // G54-S4 Task 6: preferEPUBTitle も同じ「リクエスト時に per-library override を解決」の流儀に従う。
            let ptOverride = ImportDefaults.preferEPUBTitleOverride(db: lib.db)
            let result = await importer.add(
                urls: urls,
                autoClassifyEnabled: ImportDefaults.effectiveAutoClassify(override: acOverride),
                thickThreshold: ImportDefaults.effectiveThickThreshold(override: thOverride),
                preferEPUBTitle: ImportDefaults.effectivePreferEPUBTitle(override: ptOverride),
                userExtensions: config.userExtensions())
            // 行が増えるので全リロード通知（onBookChanged はメタ更新用で新規行に効かない）。
            if !result.addedIDs.isEmpty { self.notifyStructureChanged(lib.uuid) }
            return AddBooksReplyDTO(
                addedIDs: result.addedIDs,
                alreadyPresent: result.alreadyPresent.map { $0.path },
                failed: result.failed.map { $0.0.path },
                failures: result.failed.map { Self.addBookFailure(path: $0.0.path, error: $0.1) })
        }
        // 4.2d-2: 本をライブラリから削除（エントリ＋サムネ）。?trash=true は admin 専用・edit は DB 削除のみ。
        // ?trash=true で実ファイルをゴミ箱へ（config.trashFile 注入時のみ・失敗は 500＝DB 不変・完全削除はしない）。
        api.delete("libraries/:lib/books/:id") { [self] request, context in
            // tier ゲートは解決より前（PATCH と一貫・read ユーザーへ存在情報を漏らさない）。
            let wantTrash = request.uri.queryParameters.get("trash").map { $0 == "true" || $0 == "1" } ?? false
            if wantTrash { try context.requireAdmin() } else { try context.requireEdit() }
            let (lib, row) = try await resolver.resolveBook(request, context)
            // G16 A3 セキュリティ修正: trash 削除時、実ファイルがゴミ箱内で行き着いた先
            // （resultingItemURL）はクライアントへ返す DTO には載せず、サーバー内部の trashTracker
            // にのみ記録する（restore がクライアント供給パスを信用して任意ファイルを移動できないよう
            // にするため。Arbitrary File Move via Client-Controlled Paths 対策）。
            if wantTrash {
                guard let trashFile = self.config.trashFile else { throw HTTPError(.notImplemented) }
                if row.path != nil {
                    // 動かすのは、親を実体に解いた場所の最後の構成要素（リンクならリンクそのもの）。
                    // パッケージの中・ライブラリや監視フォルダやほかの本を含むディレクトリは 403。
                    // 元の場所の記録も動かした場所（restore はそこへ戻す）。
                    let servedBundles = await dataSource.servedBundleURLs()
                    guard let target = BookFileGuard.trashTarget(forPath: row.path) else {
                        throw Self.trashNotAcceptable()
                    }
                    // Other books' paths matter only when a real directory is moved; a read failure moves nothing.
                    let type = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.type] as? FileAttributeType
                    var otherBookPaths: [String] = []
                    var watchedFolders: [String] = []
                    if type == .typeDirectory {
                        guard let books = try? lib.db.fetchAllBooks(),
                              let folders = try? Self.readWatchedFolders(lib: lib) else {
                            throw HTTPError(.internalServerError)
                        }
                        otherBookPaths = books.filter { $0.id != row.id }.compactMap(\.path)
                        watchedFolders = folders.map(\.path)
                    }
                    guard BookFileGuard.trashIsAcceptable(
                        target, watchedFolders: watchedFolders,
                        otherBookPaths: otherBookPaths, servedBundles: servedBundles) else {
                        throw Self.trashNotAcceptable()
                    }
                    let resultingURL: URL?
                    do { resultingURL = try trashFile(target) }
                    catch { throw HTTPError(.internalServerError) }
                    if let resultingURL {
                        await self.trashTracker.record(uuid: lib.uuid, bookID: row.id, trashedURL: resultingURL,
                                                       originalPath: target.path)
                    }
                }
            }
            try lib.db.deleteBook(id: row.id)
            // G16 Codex High: このサーバーが実際に削除した本の原本 path を記録する（trash の有無に
            // 関わらず）。restore がクライアント供給 dto.path をそのまま信用しないための土台
            // （詳細は DeletedBookPathTracker のドキュメントコメント）。
            if let p = row.path {
                await self.deletedPathTracker.record(uuid: lib.uuid, bookID: row.id, path: p)
            }
            let thumbDir = lib.bundleURL.appendingPathComponent("Thumbnails").appendingPathComponent(String(row.id))
            // G12b-3d smoke fix: サムネイル削除の前に表紙有無を捕捉し restore DTO に載せる
            // （restore 時にこれが true の本のみ再生成＝無表紙本に表紙を付けない）。
            // Codex G12b-3d Low: ディレクトリ存在ではなく thumbnail.jpg 実体で判定する
            // （regen がディレクトリ作成後に書込失敗した空ディレクトリを表紙ありと誤認しない）。
            let hadCover = FileManager.default.fileExists(atPath: coverURL(bundleURL: lib.bundleURL, bookID: row.id).path)
            try? FileManager.default.removeItem(at: thumbDir)
            // 行が消えるので全リロード通知（削除済み本は onBookChanged で扱えない）。
            self.notifyStructureChanged(lib.uuid)
            // G12b-3c S5: リモート undo のため、削除した行を BookRestoreDTO として返す（200＋body）。
            // path は admin のときだけ（edit は restore できないので要らない）。
            return makeBookRestoreDTO(row: row, hasCover: hadCover, revealPath: context.tier >= .admin)
        }
        // G12b-3c S5: リモート undo（削除の取り消し）。DELETE が返した BookRestoreDTO 配列をそのまま渡すと
        // restoreBook が同じ id で再挿入する。G16 A3 セキュリティ修正: trash=true 削除でファイルが
        // trashTracker に記録されている場合、DB 行復元に加えて実ファイルをゴミ箱から元の path へ
        // 移動し戻す。ファイル移動はサーバーが記録した (trashedURL, originalPath) のみを使い、
        // dto.trashedPath / dto.path のようなクライアント供給値は一切使わない。
        // G16 Codex High セキュリティ修正: dto.path 自体も無条件には信用しない。deletedPathTracker
        // （同一サーバーインスタンスでの実削除記録）と一致する場合のみ全面的に信頼し、記録が無い
        // 場合は許可ルート（監視フォルダ／現存する本のディレクトリ）より下にあるかで代替検証する
        // （ファイルの場所を指定する操作が閉じた口では、その行を戻さない）。どちらも満たさない path は「危険」として neutralize する
        // （DB 行は復元するが path は落とし、regenerateThumbnail も呼ばない＝後続の
        // DELETE ?trash=true がその行を任意ファイル移動に使えないようにする）。
        api.post("libraries/:lib/books/restore") { [self] request, context in
            try context.requireAdmin()
            let lib = try await resolver.resolveLibrary(request, context)
            let dtos = try await request.decode(as: [BookRestoreDTO].self, context: context)
            // 127.0.0.1 の口（ローカル制御）はルートを見ない（パッケージと種類は見る）。
            // ルートは、記録の無い path 付きの行を確かめるときだけ要る（本の一覧を読むため）。要るなら
            // どの行も戻す前に一度だけ作る（同じ要求で戻した行の親はルートに入れない）。
            let pathOperationsAllowed = config.allowsPathOperations()
            var roots: [String]? = nil
            var rootsReady = config.enableLocalLibraryControl || !pathOperationsAllowed
            if !rootsReady {
                for dto in dtos where dto.path != nil {
                    if await self.deletedPathTracker.peek(uuid: lib.uuid, bookID: dto.id) == nil {
                        roots = allowedRestoreRoots(lib: lib)
                        rootsReady = true
                        break
                    }
                }
            }
            let servedBundles = await dataSource.servedBundleURLs()
            let userExtensions = config.userExtensions()
            var restoredCount = 0
            var restoredIDs: [Int] = []
            for dto in dtos {
                // path 検証: サーバー記録（deletedPathTracker）が最優先の真実。あればそれを使い、
                // dto.path は無視する（クライアント供給値より常にサーバー記録を優先）。記録が無い
                // 場合のみ dto.path を許可ルートで検証する。
                var effectiveDTO = dto
                var pathIsSafe = true
                // Codex High fix: サーバー記録は peek（非破壊）で参照し、consume（take）は restoreBook
                // 成功後に行う。衝突で restoreBook が throw しても記録を失わない（trashTracker と同形）。
                let trackedPath = await self.deletedPathTracker.peek(uuid: lib.uuid, bookID: dto.id)
                if let trackedPath {
                    effectiveDTO.path = trackedPath
                } else if let p = dto.path {
                    // ファイルの場所を指定する操作が閉じた口では、記録の無い path 付きの行は戻さない
                    // （restoredIDs に入れない＝クライアントは「取り消せませんでした」を出す）。
                    guard pathOperationsAllowed else { continue }
                    if !rootsReady {
                        roots = allowedRestoreRoots(lib: lib)
                        rootsReady = true
                    }
                    pathIsSafe = await BookFileGuard.restorePathIsAcceptable(
                        path: p, roots: roots, servedBundles: servedBundles, userExtensions: userExtensions)
                    if !pathIsSafe { effectiveDTO.path = nil }
                }
                do {
                    try lib.db.restoreBook(bookRow(from: effectiveDTO))
                    restoredCount += 1
                    restoredIDs.append(dto.id)
                    // 復元成功時のみサーバー記録を consume（一度きり）。
                    if trackedPath != nil { await self.deletedPathTracker.take(uuid: lib.uuid, bookID: dto.id) }
                    // G16 A3 セキュリティ修正: trashTracker に記録があり、そのファイルが存在し、
                    // サーバーが記録した元 path が空いていれば、ゴミ箱から元の場所へ移動し戻す
                    // （degraded-safe: 元 path 占有・ゴミ箱側不在・記録なし〔サーバー再起動や
                    // DB-only 削除〕などは握り潰し／スキップし、DB 復元自体は成立させる＝
                    // ここで throw しない）。移動元/移動先は trashTracker 自身の記録のみを使うため
                    // dto.path の安全性に関わらず正しい場所へ戻る。
                    // 有無はリンクをたどらずに見る（相対・先の無いリンクも戻し、元の場所のリンクは占有とみなす）。
                    if let entry = await self.trashTracker.take(uuid: lib.uuid, bookID: dto.id),
                       Self.entryExists(atPath: entry.trashedURL.path),
                       !Self.entryExists(atPath: entry.originalPath) {
                        try? FileManager.default.moveItem(atPath: entry.trashedURL.path, toPath: entry.originalPath)
                    }
                    // G12b-3d smoke fix: ローカル undo（DB 復元＋file regenerate）と parity。
                    // 削除時に表紙があった本は、ソースアーカイブからサムネイルを再生成する
                    // （DB-only 削除はソース健在）。best-effort＝再生成失敗（ソース欠損＝trash 削除後や
                    // 抽出不可）は握り潰し、DB 復元自体は成立させる。path が未検証で危険な場合は
                    // アーカイブを一切開かない（任意ファイル読み取りの芽を摘む）。
                    if dto.hasCover == true, pathIsSafe {
                        // Bug B fix (G21 #5 smoke follow-up): decide *before* calling
                        // regenerateThumbnail whether this restore will hit the external→auto
                        // fallback branch — mirrors regenerateThumbnail's own no-op condition
                        // (`isExternal(fresh.coverImageName) && fileExists(url.path)` at its
                        // "Important #1" recheck above) rather than assuming DELETE always wiped
                        // the thumbnail (it does today, via `removeItem(at: thumbDir)` above, but
                        // pinning to the actual file-existence check keeps this correct even if
                        // that assumption ever changes, and correctly does NOT clear when the
                        // external thumbnail file is still present — the protected-no-op case).
                        let willFallBackToAuto = CoverSource.isExternal(dto.coverImageName)
                            && !FileManager.default.fileExists(
                                atPath: coverURL(bundleURL: lib.bundleURL, bookID: dto.id).path)
                        let regenOutcome = try? await Self.regenerateThumbnail(
                            bookID: dto.id, sourceURLPath: effectiveDTO.path,
                            preferredName: dto.coverImageName, bundleURL: lib.bundleURL, db: lib.db,
                            userExtensions: userExtensions, servedBundles: servedBundles)
                        // `bookRow(from:)` reintroduced the crop the DTO carried, which was
                        // authored for the now-gone external image; left in place it would
                        // distort the auto (first-page) cover the fallback just wrote. Clear it
                        // only on that fallback — a preserved external cover, or a normal
                        // auto/manual regenerate/relink (both of which guard `!isExternal` before
                        // ever calling regenerateThumbnail), keeps its own legitimately-authored
                        // crop untouched.
                        //
                        // Codex review #4 (G21 followup): additionally require that regeneration
                        // actually WROTE the auto cover (`.wroteAuto`). If the source is gone /
                        // unreadable / unsupported, `regenerateThumbnail` throws (→ `try?` yields
                        // nil) or returns `.skippedExternal`, meaning no auto cover exists; clearing
                        // the crop then would discard the restored rectangle for nothing. Only clear
                        // when the fallback both was predicted AND produced a fresh auto cover.
                        if willFallBackToAuto, regenOutcome == .wroteAuto {
                            // Smoke H3 fix (G21 followup): the external image is unrecoverable and we
                            // wrote a plain auto (first-page) cover, so the row is auto now. Drop the
                            // @external sentinel too — otherwise coverImageName stays @external while
                            // the image is auto, leaving the book stuck (regenerate/relink disabled by
                            // the isExternal guard, "revert to auto" still offered). Mirror the local
                            // AppState.regenerateThumbnail fallback.
                            try? lib.db.updateBook(id: dto.id, patch: BookPatch(clearCoverImageName: true))
                            try? lib.db.updateBookCoverCropRect(id: dto.id, json: nil)
                        }
                    }
                } catch {
                    // id が既に別の本に再利用されている（restoreBook は plain INSERT なので
                    // UNIQUE 制約違反として届く）。この行はスキップし、他の行の復元は継続する
                    // （1 行の衝突でバッチ全体を失敗させない／別の本を上書きしない）。
                }
            }
            if restoredCount > 0 { self.notifyStructureChanged(lib.uuid) }
            // G16 A1: 実際に復元できた件数をクライアントへ返す（衝突でスキップされた行があると
            // restored < requested になり、UI が「取り消せませんでした」等を判断できる）。
            // G16 Codex Critical: restoredIDs も返す。クライアントは redo（再削除）をこの一覧に
            // 絞ることで、部分復元のとき「復元されなかった id」を巻き込んで再利用先の別の本を
            // 誤って消すのを防ぐ。
            return RestoreResultDTO(restored: restoredCount, requested: dtos.count, restoredIDs: restoredIDs)
        }
        // 4.2c-6b: 表紙候補（アーカイブのページ名一覧）。
        // G54-S3e（spec §2.5）: 以前は失敗を try? で握り潰し、候補が空になる原因を追えなかった。段ごとに warning を出す
        // （本の ID とエラーの要約は public、パスは private）。応答は変えない（空の 200。開く前の確かめで断った行だけ 404）。
        api.get("libraries/:lib/books/:id/cover-candidates") { [self] request, context in
            _ = try await resolver.resolveBook(request, context)
            return try await queuedImage(resolver, request, context) { _, row in
                var entries: [String] = []
                if let path = row.path {
                    // 開くのは確かめた実体。ライブラリのパッケージの中を指す行は 404。
                    guard let url = BookFileGuard.openableURL(for: row, servedBundles: await dataSource.servedBundleURLs()) else {
                        throw HTTPError(.notFound)
                    }
                    // G64: 足したアーカイブも候補を出す（サーバの一覧で振る）。
                    if let ex = BookExtractors.coverExtractor(for: url, userExtensions: config.userExtensions()) {
                        do {
                            entries = try await ex.listImageEntries(in: url).names
                        } catch {
                            Self.logger.warning("cover-candidates: listing failed bookID=\(row.id, privacy: .public) path=\(path, privacy: .private) error=\(Self.diagnosticSummary(of: error), privacy: .public)")
                        }
                    } else {
                        // G54-S3e 最終レビュー: カバー抽出器を持たない形式（テキスト EPUB 等）は正常な結果であり
                        // 異常ではない。warning ではなく info。
                        Self.logger.info("cover-candidates: unsupported format bookID=\(row.id, privacy: .public) path=\(path, privacy: .private)")
                    }
                } else {
                    Self.logger.warning("cover-candidates: no path bookID=\(row.id, privacy: .public)")
                }
                return CoverCandidatesDTO(entries: entries, current: row.coverImageName)
            }
        }
        // 4.2c-6b: 選択ページ画像（クロップ編集プレビュー）。?name=<entry>&maxw=<px>。
        // G54-S3e（spec §2.5）: 失敗した guard ごとに warning（本の ID・エラーの要約は public、パスと項目名は private）。
        // ETag は行と名前だけで作れるので、304 は順番待ちと展開の前に返す。
        api.get("libraries/:lib/books/:id/entry-image") { [self] request, context in
            let name = request.uri.queryParameters.get("name")
            /// 行から、開く実体・抽出器・ETag を決める（待つ前と、枠を取った後の行で 1 回ずつ使う）。
            @Sendable func source(of row: BookRow) async throws -> (name: String, path: String, url: URL,
                                                                    extractor: CoverImageExtractor, etag: String) {
                guard let name else {
                    Self.logger.warning("entry-image: no name bookID=\(row.id, privacy: .public)")
                    throw HTTPError(.notFound)
                }
                guard let path = row.path else {
                    Self.logger.warning("entry-image: no path bookID=\(row.id, privacy: .public)")
                    throw HTTPError(.notFound)
                }
                // 開くのは確かめた実体。ライブラリのパッケージの中を指す行は 404。
                guard let url = BookFileGuard.openableURL(for: row, servedBundles: await dataSource.servedBundleURLs()) else {
                    throw HTTPError(.notFound)
                }
                guard let ex = BookExtractors.coverExtractor(for: url, userExtensions: config.userExtensions()) else {
                    // G54-S3e 最終レビュー: カバー抽出器を持たない形式は正常な結果。warning ではなく info。
                    Self.logger.info("entry-image: unsupported format bookID=\(row.id, privacy: .public) path=\(path, privacy: .private)")
                    throw HTTPError(.notFound)
                }
                // fnv1aHash（ContentEndpoints.swift）を使う。String.hashValue はプロセスをまたいで
                // 安定しない per-process seed のため、再起動のたびに ETag が変わって 304 が壊れる
                // （最終レビュー Finding 3・bookETag と同じ理由）。
                let etag = bookETag(for: row) + "-entry-" + String(fnv1aHash(name), radix: 36)
                return (name, path, url, ex, etag)
            }
            let (_, row) = try await resolver.resolveBook(request, context)
            if request.headers[.ifNoneMatch] == (try await source(of: row)).etag { return Response(status: .notModified) }
            return try await queuedImage(resolver, request, context) { _, row in
                let (name, path, url, ex, etag) = try await source(of: row)
                var data: Data
                do {
                    data = try await ex.extractCoverImage(from: url, preferredName: name)
                } catch {
                    Self.logger.warning("entry-image: extraction failed bookID=\(row.id, privacy: .public) entry=\(name, privacy: .private) path=\(path, privacy: .private) error=\(Self.diagnosticSummary(of: error), privacy: .public)")
                    throw HTTPError(.notFound)
                }
                let maxw = request.uri.queryParameters.get("maxw", as: Int.self)
                if let maxw, maxw > 0 { data = config.transcoder.scaled(data, maxWidth: maxw) }
                return cacheableImageResponse(data: data, etag: etag, request: request)
            }
        }
        // 4.2c-6b: 表紙更新（RW）。coverImageName 更新時は thumbnail を再生成する。
        api.put("libraries/:lib/books/:id/cover") { [self] request, context in
            try context.requireEdit()
            let (lib, row) = try await resolver.resolveBook(request, context)
            let body = try await request.decode(as: CoverUpdateRequest.self, context: context)
            let servedBundles = await dataSource.servedBundleURLs()
            var outcome = CoverRegenOutcome.wroteAuto
            if body.setCoverImageName {
                // 表紙を作る元を開けない行（パッケージの中）は、記録を変える前に 404 で断る（regenerateThumbnail と同じ）。
                if row.path != nil, BookFileGuard.openableURL(for: row, servedBundles: servedBundles) == nil {
                    throw HTTPError(.notFound)
                }
                if let name = body.coverImageName {
                    outcome = try await Self.chooseCoverImage(
                        name, for: row, bundleURL: lib.bundleURL, db: lib.db,
                        userExtensions: config.userExtensions(), servedBundles: servedBundles)
                } else {
                    try lib.db.updateBook(id: row.id, patch: BookPatch(clearCoverImageName: true))
                    outcome = try await Self.regenerateThumbnail(
                        bookID: row.id, sourceURLPath: row.path, preferredName: nil,
                        bundleURL: lib.bundleURL, db: lib.db, userExtensions: config.userExtensions(),
                        servedBundles: servedBundles)
                }
            }
            // 別のクライアントの外部の表紙を残したときは、選んだ画像のための切り抜きを当てない。
            if body.setCoverCropRect, outcome != .skippedExternal {
                try lib.db.updateBookCoverCropRect(id: row.id, json: body.coverCropRect)
            }
            self.notifyBookChanged(lib.uuid, row.id)
            let updated = (try? lib.db.fetchBook(id: row.id)) ?? row
            return makeBookDetailDTO(from: updated, revealPath: revealsBookPath(context))
        }
        // G21 #5: 1 冊だけ表紙を今のファイルから作り直す（RW）。庫全体の再生成
        // （maintenance/compress-covers）は 12,000 冊規模で現実的でないため、単冊経路を用意する。
        // 外部表紙（手動アップロード）は上書きしない。アーカイブ内エントリを手動指定した本は
        // coverImageName を preferredName として尊重し、同じエントリから作り直す。
        api.post("libraries/:lib/books/:id/cover/regenerate") { [self] request, context in
            try context.requireEdit()
            let (lib, row) = try await resolver.resolveBook(request, context)
            guard !CoverSource.isExternal(row.coverImageName) else {
                // 外部表紙は再抽出対象外。現状を返して no-op とする（エラーにはしない）。
                return makeBookDetailDTO(from: row, revealPath: revealsBookPath(context))
            }
            try await Self.regenerateThumbnail(
                bookID: row.id, sourceURLPath: row.path, preferredName: row.coverImageName,
                bundleURL: lib.bundleURL, db: lib.db, userExtensions: config.userExtensions(),
                servedBundles: await dataSource.servedBundleURLs())
            self.notifyBookChanged(lib.uuid, row.id)
            let updated = (try? lib.db.fetchBook(id: row.id)) ?? row
            return makeBookDetailDTO(from: updated, revealPath: revealsBookPath(context))
        }
        // G4b: 外部画像を表紙に（RW）。画像バイトを thumbnail.jpg として保存＋coverImageName="@external"＋crop。
        api.put("libraries/:lib/books/:id/cover-image") { [self] request, context in
            try context.requireEdit()
            _ = try await resolver.resolveBook(request, context)
            let imageData: Data
            do {
                let buffer = try await request.body.collect(upTo: 30 * 1024 * 1024)   // 上限 30MB
                imageData = Data(buffer: buffer)
            } catch is NIOTooManyBytesError {
                throw HTTPError(.contentTooLarge)   // 30MB 超 → 413
            }
            // 本文を受け取る時間は、順番待ちの時間に数えない。
            let uploadedAt = ContinuousClock.now
            // 画素数は見出しだけで確かめ、多すぎる画像は解かずに断る。
            guard !imageData.isEmpty, let pixels = CoverJPEG.pixelCount(of: imageData) else {
                throw HTTPError(.badRequest)
            }
            if pixels > loadControl.limits.coverPixels { throw limitError(.imageTooLarge) }
            // 寸法にかかわらず JPEG に書き直したものだけを保存する。書き直せない（空・画像として読めない）なら 400。
            // 保存は枠を返してから、待った後に解決し直した書庫と本へ行う。
            let (lib, row, resized) = try await queuedImage(resolver, request, context, waitFrom: uploadedAt) { lib, row in
                guard let resized = CoverJPEG.fromImageData(imageData, maxPixelSize: 1200) else {
                    throw HTTPError(.badRequest)
                }
                return (lib, row, resized)
            }
            let thumbURL = coverURL(bundleURL: lib.bundleURL, bookID: row.id)
            try FileManager.default.createDirectory(
                at: thumbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try resized.write(to: thumbURL, options: .atomic)
            var patch = BookPatch()
            patch.coverImageName = CoverSource.externalSentinel
            try lib.db.updateBook(id: row.id, patch: patch)
            // crop 未指定=解除（G4a の setExternalCover と同 atomicity＝新表紙に旧 crop を残さない）。
            try lib.db.updateBookCoverCropRect(id: row.id, json: request.uri.queryParameters.get("crop"))
            self.notifyBookChanged(lib.uuid, row.id)
            let updated = (try? lib.db.fetchBook(id: row.id)) ?? row
            return makeBookDetailDTO(from: updated, revealPath: revealsBookPath(context))
        }
        // 4.2c-8: ラベルカスタマイズ取得（R 可）。未設定キーは空マップ。
        api.get("libraries/:lib/label-settings") { request, context in
            let lib = try await resolver.resolveLibrary(request, context)
            func decodeMap(_ key: String) -> [String: String] {
                guard let json = (try? lib.db.getLibrarySetting(key: key)) ?? nil,
                      let data = json.data(using: .utf8),
                      let map = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
                return map
            }
            return LabelSettingsDTO(
                customFieldLabels: decodeMap("custom_field_labels"),
                customBookTypeLabels: decodeMap("custom_book_type_labels"))
        }
        // 4.2c-8: ラベルカスタマイズ保存（RW 必須）。キー名・JSON 形式はローカル LibrarySettings と同一。
        api.put("libraries/:lib/label-settings") { [self] request, context in
            try context.requireEdit()
            let lib = try await resolver.resolveLibrary(request, context)
            let body = try await request.decode(as: LabelSettingsDTO.self, context: context)
            func encodeMap(_ map: [String: String]) -> String {
                let cleaned = map.filter { !$0.value.isEmpty }
                let data = (try? JSONEncoder().encode(cleaned)) ?? Data("{}".utf8)
                return String(decoding: data, as: UTF8.self)
            }
            try lib.db.setLibrarySetting(key: "custom_field_labels", value: encodeMap(body.customFieldLabels))
            try lib.db.setLibrarySetting(key: "custom_book_type_labels", value: encodeMap(body.customBookTypeLabels))
            self.notifySettingsChanged(lib.uuid)
            return LabelSettingsDTO(
                customFieldLabels: body.customFieldLabels.filter { !$0.value.isEmpty },
                customBookTypeLabels: body.customBookTypeLabels.filter { !$0.value.isEmpty })
        }
        // A2: 監視フォルダ設定の取得（R 可）。G12b-2c: subfolderMode ＋ presets を同梱。
        // admin 以外には path を表示名（最後の要素）に、baseline を空にして返す。
        api.get("libraries/:lib/watch-config") { [config] request, context in
            let lib = try await resolver.resolveLibrary(request, context)
            return try Self.buildWatchConfigDTO(lib: lib, revealPaths: context.tier >= .admin,
                                                pathOperationsAllowed: config.allowsPathOperations())
        }
        // A2: 監視フォルダ設定の更新（RW）。blind-replace ではなく id マージ:
        // 既存 id は baseline をサーバ保持・編集反映／新規 id とパスを変えた id はパス検証＋baseline スキャン／
        // 消えた id は削除。本文の id の重複は 400。
        // ファイルの場所を指定する操作が閉じた口では、新規 id とパスの変更（保存値との文字列の完全一致で比べる）を
        // 含む本文を丸ごと 403 で断る（何も書かない）。オン・オフ・プリセット・サブフォルダの扱い・外すことは通す。
        api.put("libraries/:lib/watch-config") { [self, config] request, context in
            try context.requireAdmin()
            let lib = try await resolver.resolveLibrary(request, context)
            let dto = try await request.decode(as: WatchConfigDTO.self, context: context)
            guard Set(dto.folders.map(\.id)).count == dto.folders.count else {
                throw HTTPError(.badRequest, message: L10n.text("監視フォルダの id が重複しています"))
            }

            // 既存保管フォルダを id でマップ（保存値に重複があれば最初の項を使う）
            let existing = Self.storedWatchedFolders(lib: lib)
            let existingByID = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            // 新規 id か、保存値とパスが違う id（どちらも場所の指定）。比較は UTF-8 のバイト列の完全一致
            // （String の == は正規化の違いを同じとみなすため使わない）。
            let specifiesLocation: (WatchedFolderDTO) -> Bool = { f in
                guard let prior = existingByID[f.id] else { return true }
                return !prior.path.utf8.elementsEqual(f.path.utf8)
            }
            let locationChanges = dto.folders.filter(specifiesLocation)
            if !locationChanges.isEmpty {
                guard config.allowsPathOperations() else { throw Self.pathOperationsDisabled() }
                // パス検証（実在するディレクトリで、どのライブラリのパッケージの中でもない）を先に全部済ませる
                let servedBundles = await dataSource.servedBundleURLs()
                for f in locationChanges {
                    var isDir: ObjCBool = false
                    guard let resolvedPath = BookFileGuard.resolved(f.path),
                          !BookFileGuard.isInsideLibraryPackage(resolvedPath, servedBundles: servedBundles),
                          FileManager.default.fileExists(atPath: resolvedPath.path, isDirectory: &isDir),
                          isDir.boolValue else {
                        throw HTTPError(.badRequest, message: L10n.format("監視フォルダのパスが無効です: %@", f.path))
                    }
                }
            }

            var merged: [WatchedFolder] = []
            for f in dto.folders {
                let mode = WatchedFolder.SubfolderMode(rawValue: f.subfolderMode.rawValue) ?? .topLevelOnly
                if let prior = existingByID[f.id], !specifiesLocation(f) {
                    // 既存: パスと baseline はサーバ保持、編集フィールドを反映
                    merged.append(WatchedFolder(id: f.id, path: prior.path, enabled: f.enabled,
                                                presetID: f.presetID, baseline: prior.baseline, subfolderMode: mode))
                } else {
                    // 新規・パスの変更: baseline = 現在の中身（既存スキップ）
                    let baseline = WatchFolderScanner.enumerateCandidates(
                        folder: URL(fileURLWithPath: f.path), mode: mode).map { $0.path }
                    merged.append(WatchedFolder(id: f.id, path: f.path, enabled: f.enabled,
                                                presetID: f.presetID, baseline: baseline, subfolderMode: mode))
                }
            }

            try lib.db.setLibrarySetting(key: "folder_watch_enabled", value: dto.enabled ? "true" : "false")
            let data = try JSONEncoder().encode(merged)
            try lib.db.setLibrarySetting(key: "watched_folders", value: String(decoding: data, as: UTF8.self))
            self.notifySettingsChanged(lib.uuid)
            return try Self.buildWatchConfigDTO(lib: lib, revealPaths: true)
        }
        // G12b-3a: 監視フォルダの今すぐスキャン（admin）。ホストの FolderWatcher を発火。
        // G72 B19②: 頼む先（onScanNowRequested）が無い口では 501（以前は何もせず 204 を返していた）。
        api.post("libraries/:lib/watch/scan-now") { [self] request, context in
            try context.requireAdmin()
            guard let onScanNowRequested = config.onScanNowRequested else { throw HTTPError(.notImplemented) }
            let lib = try await resolver.resolveLibrary(request, context)
            onScanNowRequested(lib.uuid)
            return HTTPResponse.Status.noContent
        }
        // G12b-3c: 既存フォルダ一括再取込（admin）= 該当 folder の baseline をクリアして scan。
        // dedup が既取込済みファイルの再取込を防ぐため、baseline を空にしても実害はない。
        // G72 B19②: 頼む先が無い口では、baseline を書き換える前に 501 で止める。
        api.post("libraries/:lib/watch/import-existing") { [self] request, context in
            try context.requireAdmin()
            guard let onScanNowRequested = self.config.onScanNowRequested else { throw HTTPError(.notImplemented) }
            let lib = try await resolver.resolveLibrary(request, context)
            let req = try await request.decode(as: ImportExistingRequest.self, context: context)

            // 既存の watched_folders を読み、該当 id の baseline を [] にして保存（他 folder/フィールドは保持）。
            let existingJSON = (try? lib.db.getLibrarySetting(key: "watched_folders")) ?? nil
            var folders: [WatchedFolder] = existingJSON.flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONDecoder().decode([WatchedFolder].self, from: $0) } ?? []
            guard let idx = folders.firstIndex(where: { $0.id == req.folderID }) else { throw HTTPError(.notFound) }
            folders[idx].baseline = []
            let data = try JSONEncoder().encode(folders)
            try lib.db.setLibrarySetting(key: "watched_folders", value: String(decoding: data, as: UTF8.self))
            self.notifySettingsChanged(lib.uuid)  // ホストが reloadWatchedFolders + reloadFolderWatcher
            onScanNowRequested(lib.uuid)  // G12b-3a と同じ scan 発火経路
            return HTTPResponse.Status.noContent
        }
        // A2: ライブラリロック設定（admin）。パスワードを salt+hash で DB に保存。
        // G27a Task6: 既存ロックがある場合は変更にも現パスワードを要求する（解除と同じ扱いに揃える）。
        // 以前は変更が無検証だったため、解錠済みの端末を離席中に第三者がパスワードを上書きし
        // 所有権を奪えた（GUI の解除は元々パスワード必須だったのに対する非対称の脆弱性）。
        // G27a task 8 (Codex High #1・TOCTOU): 以前は「検証してから無条件で書く」の 2 段が
        // 分離しており、①攻撃者が旧パスワードで検証を通す → ②正規利用者が先に変更 →
        // ③攻撃者の書き込みが後から着地して正規の変更を上書き、という compare-and-set 抜けの
        // 窓があった。今は `verifiedCredential(for:)` が返す**照合した credential 世代**
        // （遅延 PBKDF2 移行が起きていればその移行後の hash）を条件にした DB 側 compare-and-set
        // （`Database.compareAndSetLibrarySettings`）へ書き込みを委ねる。移行後の hash を条件に
        // 使うのは、移行自体が「この検証を起こした本人」による正当な値更新であり、移行前の hash を
        // 条件にすると移行直後の書き込みが毎回「他者に変更された」と誤判定されてしまうため。
        api.post("libraries/:lib/lock") { [self] request, context in
            try context.requireAdmin()
            let lib = try await resolver.resolveLibrary(request, context)
            let body = try await request.decode(as: LockRequest.self, context: context)
            guard !body.password.isEmpty else { throw HTTPError(.badRequest) }
            // 既存ロックの有無は、書き込みの条件を決めるためにここで DB からもう一度読む（`resolve` が判定に使った
            // のと同じ源。`lib.isLocked` はその判定だが、本文を読む間に変わりうるので書く直前の値を使う）。
            // G62: 読めなければ 503（`currentLockCredential()` のように nil＝「未施錠」に化けさせない）。
            let expectedHash: String?
            if try lib.lockCredentialOrUnavailable() != nil {
                // 認証(admin bearer token)は通っているが、ロック自体の所有権証明（現パスワード）が
                // 無い/誤っている → 403（401 ではない）。比較は LibraryLock.verifiedCredential 経由
                // （constant-time 比較・旧形式からの遅延移行を再利用し、自前比較を書かない）。
                guard let currentPassword = body.currentPassword, !currentPassword.isEmpty else {
                    throw Self.wrongPassword
                }
                expectedHash = try await verifyCurrentLockPassword(currentPassword, lib: lib, context: context)
            } else {
                // 新規施錠: 「hash キーがまだ存在しない」ことを条件にする
                // （二重の同時「新規施錠」の race 防止）。
                expectedHash = nil
            }
            let salt = LibraryLock.generateSalt()
            let hash = LibraryLock.computeHash(password: body.password, saltHex: salt)
            // G25c: salt と hash は**組で意味を持つ**ため単一トランザクションで書く。
            // 別々に書くと同時実行や外部変更と交錯して `salt B + hash A` が残り、
            // どのパスワードでも解錠できない庫になりうる。
            let applied = try lib.db.compareAndSetLibrarySettings(
                conditionKey: "lock_password_hash", expectedValue: expectedHash,
                newValues: ["lock_password_salt": salt, "lock_password_hash": hash])
            guard applied else {
                // 検証に使った資格情報（または「未施錠」という前提）が既に古い。DB は未変更。
                throw HTTPError(.conflict)
            }
            self.notifySettingsChanged(lib.uuid)
            return HTTPResponse.Status.noContent
        }
        // A2: ライブラリロック解除（admin）。hash と salt を削除。
        // G27a Task6: 既存ロックがあれば現パスワード必須（POST 変更と同じ規則）。DELETE のボディで
        // 受け取る（body 付き DELETE は本ファイルの shelves/:id/books で既に使っている作法）。
        // ロックが無ければボディ自体を省略でき、後方互換（旧クライアントの無ボディ DELETE）を壊さない。
        // G27a task 8: 同上、compare-and-set に載せ替え（TOCTOU を閉じる）。
        api.delete("libraries/:lib/lock") { [self] request, context in
            try context.requireAdmin()
            let lib = try await resolver.resolveLibrary(request, context)
            // G62: 施錠の有無は DB から読み直し、読めなければ 503。閉じかけの書庫で「解除した」（204）と答えて
            // 設定の変更を知らせない（`currentLockCredential()` は閉じた DB で nil＝「施錠なし」に化ける）。
            guard try lib.lockCredentialOrUnavailable() != nil else {
                // ロックが無い: 消す物が無いので no-op 成功（旧クライアントの無ボディ DELETE と互換）。
                // G72 B19③: 何も変えていないので settingsChanged は出さない。
                return HTTPResponse.Status.noContent
            }
            let currentPassword = try await Self.decodeOptionalLockRemoveBody(request, context: context)
            guard let currentPassword, !currentPassword.isEmpty else { throw Self.wrongPassword }
            let verified = try await verifyCurrentLockPassword(currentPassword, lib: lib, context: context)
            // G25c: 解除も組でまとめて消す（片方だけ残る中間状態を作らない）。
            let applied = try lib.db.compareAndDeleteLibrarySettings(
                conditionKey: "lock_password_hash", expectedValue: verified,
                keysToDelete: ["lock_password_hash", "lock_password_salt"])
            guard applied else {
                // 検証に使った資格情報が既に古い（他者が同時に変更/解除した）。DB は未変更。
                throw HTTPError(.conflict)
            }
            self.notifySettingsChanged(lib.uuid)
            return HTTPResponse.Status.noContent
        }
        // A2: per-library 取り込み設定の取得（R 可）。未設定キーは nil（= グローバル既定に委譲）。
        api.get("libraries/:lib/import-config") { request, context in
            let lib = try await resolver.resolveLibrary(request, context)
            let ac = ((try? lib.db.getLibrarySetting(key: ImportDefaults.libAutoClassifyKey)) ?? nil).map { $0 == "1" || $0 == "true" }
            let th = ((try? lib.db.getLibrarySetting(key: ImportDefaults.libThickThresholdKey)) ?? nil).flatMap { Int($0) }
            // G54-S4 Task 7: preferEPUBTitle も autoClassifyEnabled と同じ扱い（未設定は nil＝グローバル既定に委譲）。
            let pt = ImportDefaults.preferEPUBTitleOverride(db: lib.db)
            return ImportConfigDTO(autoClassifyEnabled: ac, thickBookThreshold: th, preferEPUBTitle: pt)
        }
        // A2: per-library 取り込み設定の更新（RW）。nil 指定は override 削除（= グローバル既定へ戻す）。
        api.put("libraries/:lib/import-config") { [self] request, context in
            try context.requireAdmin()
            let lib = try await resolver.resolveLibrary(request, context)
            let dto = try await request.decode(as: ImportConfigDTO.self, context: context)
            if let ac = dto.autoClassifyEnabled { try lib.db.setLibrarySetting(key: ImportDefaults.libAutoClassifyKey, value: ac ? "true" : "false") } else { try lib.db.deleteLibrarySetting(key: ImportDefaults.libAutoClassifyKey) }
            // G72 B19①: 収めた値を保存し、応答にも同じ値を返す（GET と一致させる・general-settings と同じ）。
            let clampedTh = dto.thickBookThreshold.map { max(5, min(100, $0)) }
            if let th = clampedTh { try lib.db.setLibrarySetting(key: ImportDefaults.libThickThresholdKey, value: String(th)) } else { try lib.db.deleteLibrarySetting(key: ImportDefaults.libThickThresholdKey) }
            // G54-S4 Task 7: 値を指定したら上書き、指定しなければ DB の鍵を消して既定へ戻す（autoClassifyEnabled と同じ形）。
            if let pt = dto.preferEPUBTitle { try lib.db.setLibrarySetting(key: ImportDefaults.libPreferEPUBTitleKey, value: pt ? "true" : "false") } else { try lib.db.deleteLibrarySetting(key: ImportDefaults.libPreferEPUBTitleKey) }
            self.notifySettingsChanged(lib.uuid)
            return ImportConfigDTO(autoClassifyEnabled: dto.autoClassifyEnabled, thickBookThreshold: clampedTh,
                                   preferEPUBTitle: dto.preferEPUBTitle)
        }
        // G12b-3a: 一般設定の取得（R 可）。
        api.get("libraries/:lib/general-settings") { request, context in
            let lib = try await resolver.resolveLibrary(request, context)
            let nameRaw: String? = (try? lib.db.getLibrarySetting(key: "display_name")) ?? nil
            let name: String = nameRaw ?? ""
            let enabledRaw: String? = (try? lib.db.getLibrarySetting(key: "backup_enabled")) ?? nil
            // 既定は true（LibrarySettings.defaultBackupEnabled と一致）。キー未設定の legacy
            // ライブラリで false を返すと、admin が一般タブを保存した際にバックアップが静かに
            // 無効化されるため（Codex review Important #1）。
            let enabled: Bool = enabledRaw.map { $0 == "1" || $0 == "true" } ?? true
            let gensRaw: String? = (try? lib.db.getLibrarySetting(key: "backup_generations")) ?? nil
            let gens: Int = gensRaw.flatMap { Int($0) } ?? 5
            return GeneralSettingsDTO(displayName: name, backupEnabled: enabled, backupGenerations: gens)
        }
        // G12b-3a: 一般設定の更新（admin）。
        api.put("libraries/:lib/general-settings") { [self] request, context in
            try context.requireAdmin()
            let lib = try await resolver.resolveLibrary(request, context)
            let dto = try await request.decode(as: GeneralSettingsDTO.self, context: context)
            let clampedGens = max(1, min(20, dto.backupGenerations))
            try lib.db.setLibrarySetting(key: "display_name", value: dto.displayName)
            try lib.db.setLibrarySetting(key: "backup_enabled", value: dto.backupEnabled ? "true" : "false")
            try lib.db.setLibrarySetting(key: "backup_generations", value: String(clampedGens))
            self.notifySettingsChanged(lib.uuid)
            // クランプ後の値をエコーして GET と一致させる（Codex review Minor）。
            return GeneralSettingsDTO(displayName: dto.displayName, backupEnabled: dto.backupEnabled, backupGenerations: clampedGens)
        }
        // G12b-3c: 命名プリセット集合の取得（R 可）。
        api.get("libraries/:lib/presets") { request, context in
            let lib = try await resolver.resolveLibrary(request, context)
            let raw: String? = (try? lib.db.getLibrarySetting(key: "filename_format_presets")) ?? nil
            let defID: String = ((try? lib.db.getLibrarySetting(key: "filename_format_default_id")) ?? nil) ?? ""
            var presets: [FilenameFormatPreset] = []
            if let raw, let data = raw.data(using: .utf8) { presets = (try? JSONDecoder().decode([FilenameFormatPreset].self, from: data)) ?? [] }
            if presets.isEmpty {
                // 空/未設定はローカル既定の単一プリセット相当にフォールバック。
                let fmt = ((try? lib.db.getLibrarySetting(key: "filename_format")) ?? nil) ?? "(@genre) [@keywordB] [@author] @title"
                presets = [FilenameFormatPreset(id: "default", name: "既定", format: fmt)]  // l10n:ignore stored preset name (persisted; user-renamable, parity with FilenameFormatPresetLogic.migrate)
            }
            let dto = PresetSetDTO(presets: presets.map { FilenameFormatPresetDTO(id: $0.id, name: $0.name, format: $0.format) },
                                   defaultID: FilenameFormatPresetLogic.validatedDefaultID(presets: presets, requested: defID))
            return dto
        }
        // G12b-3c: 命名プリセット集合の更新（admin）。空配列は 400。
        api.put("libraries/:lib/presets") { [self] request, context in
            try context.requireAdmin()
            let lib = try await resolver.resolveLibrary(request, context)
            let dto = try await request.decode(as: PresetSetDTO.self, context: context)
            // Codex review (G12b-3c): format が nil/空文字（空白のみ含む）のプリセットを許すと、
            // 共有 DB キー filename_format_presets に "" が永続化され、ローカル側の読み取りも壊れる。
            // 1 件でも無効なら 400 でリクエスト全体を拒否する（部分保存はしない）。
            guard dto.presets.allSatisfy({ !($0.format ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw HTTPError(.badRequest, message: L10n.text("各プリセットに format が必要です"))
            }
            let presets = dto.presets.map { FilenameFormatPreset(id: $0.id, name: $0.name, format: $0.format ?? "") }
            guard !presets.isEmpty else { throw HTTPError(.badRequest, message: L10n.text("プリセットは最低 1 個必要です")) }
            let validDefault = FilenameFormatPresetLogic.validatedDefaultID(presets: presets, requested: dto.defaultID)
            let encoded = String(decoding: try JSONEncoder().encode(presets), as: UTF8.self)
            try lib.db.setLibrarySetting(key: "filename_format_presets", value: encoded)
            try lib.db.setLibrarySetting(key: "filename_format_default_id", value: validDefault)
            self.notifySettingsChanged(lib.uuid)
            return PresetSetDTO(presets: presets.map { FilenameFormatPresetDTO(id: $0.id, name: $0.name, format: $0.format) }, defaultID: validDefault)
        }
        // G12b-3a: 整合性チェック（admin・非破壊）。
        api.get("libraries/:lib/integrity-check") { request, context in
            try context.requireAdmin()
            let lib = try await resolver.resolveLibrary(request, context)
            let rows = (try? lib.db.integrityCheck()) ?? [IntegrityCheckDTO.errorRow]
            return IntegrityCheckDTO(healthy: rows == ["ok"], rows: rows)
        }
        // G12b-3a: 今すぐバックアップ（admin）。同一 lib.db から作成し世代 prune。
        api.post("libraries/:lib/backup-now") { request, context in
            try context.requireAdmin()
            let lib = try await resolver.resolveLibrary(request, context)
            let gens = ((try? lib.db.getLibrarySetting(key: "backup_generations")) ?? nil).flatMap { Int($0) } ?? 5
            _ = try BackupManager.makeBackup(from: lib.db, bundleURL: lib.bundleURL, timestamp: BackupManager.timestampNow())
            do {
                try BackupManager.prune(in: BackupManager.backupsDir(for: lib.bundleURL), keep: gens)
            } catch {
                Self.backupLogger.warning("backup prune failed for \(lib.uuid, privacy: .public): \(String(describing: error), privacy: .public)")
            }
            return HTTPResponse.Status.noContent
        }
        // G12b-3b: メタ補完（admin・非同期ジョブ）。
        api.post("libraries/:lib/maintenance/complete-metadata") { request, context in
            try context.requireAdmin()
            let lib = try await resolver.resolveLibrary(request, context)
            let started = await self.maintenanceRegistry.start(library: lib.uuid, job: "complete-metadata") { progress, isCancelled in
                try await MetadataCompletion.fillMissingSeriesVolume(
                    in: lib.db,
                    progress: { d, t in progress(d, t) },
                    isCancelled: { await isCancelled() }
                )
            }
            return started ? HTTPResponse.Status.accepted : HTTPResponse.Status.conflict
        }
        // G12b-3b: 表紙圧縮（admin・非同期ジョブ）。
        api.post("libraries/:lib/maintenance/compress-covers") { request, context in
            try context.requireAdmin()
            let lib = try await resolver.resolveLibrary(request, context)
            let servedBundles = await dataSource.servedBundleURLs()
            let started = await self.maintenanceRegistry.start(library: lib.uuid, job: "compress-covers") { progress, isCancelled in
                try await CoverCompression.compressOversizedCovers(
                    db: lib.db, bundleURL: lib.bundleURL,
                    progress: { d, t in progress(d, t) },
                    isCancelled: { await isCancelled() },
                    userExtensions: self.config.userExtensions(),
                    // 表紙を作る元は、開く前の確かめを通した実体（パッケージの中を指す本は飛ばす）。
                    sourceURL: { BookFileGuard.openableURL(for: $0, servedBundles: servedBundles) }
                )
            }
            return started ? HTTPResponse.Status.accepted : HTTPResponse.Status.conflict
        }
        // G12b-3b: 実行中メンテナンスの中断（admin・実行中ジョブが無ければ no-op）。
        api.post("libraries/:lib/maintenance/cancel") { request, context in
            try context.requireAdmin()
            let lib = try await resolver.resolveLibrary(request, context)
            await self.maintenanceRegistry.cancel(library: lib.uuid)
            return HTTPResponse.Status.noContent
        }
        // G27b: メンテナンス進捗の問い合わせ（隣接する maintenance ルートと同じ admin 権限）。
        // 31 時間規模のフルスキャンを CLI から SSE を張らずに確認できるようにする。
        api.get("libraries/:lib/maintenance/status") { request, context in
            try context.requireAdmin()
            let lib = try await resolver.resolveLibrary(request, context)
            guard let status = await self.maintenanceRegistry.status(library: lib.uuid) else {
                return MaintenanceStatusReply(running: false)
            }
            return MaintenanceStatusReply(
                running: true, job: status.job, done: status.done, total: status.total,
                startedAt: Int64(status.startedAt.timeIntervalSince1970))
        }
        // G27b Task5: フル CRC スキャン（31 時間規模）を非同期ジョブとして起動する。
        // complete-metadata/compress-covers と同じ形（同じ maintenanceRegistry・同じ admin 権限・
        // 202/409 の使い分け）を踏襲する ―― ここだけ別のジョブ機構やロールを発明しない。
        // 進捗・中断は既存の GET maintenance/status・POST maintenance/cancel をそのまま使う
        // （full-scan 専用の状態確認/中断エンドポイントは追加しない）。
        api.post("libraries/:lib/integrity/full-scan") { request, context in
            try context.requireAdmin()
            let lib = try await resolver.resolveLibrary(request, context)
            let dto = try await request.decode(as: FullScanStartRequest.self, context: context)
            let mode = try Self.parseFullScanMode(dto.mode)
            let servedBundles = await dataSource.servedBundleURLs()
            let started = await self.maintenanceRegistry.start(library: lib.uuid, job: "full-scan") { progress, isCancelled in
                // `isCancelled` は registry の run クロージャ引数として非 escaping で渡ってくるが、
                // FullIntegrityScanner.scan の isCancelled は @escaping（内部で保持しつつ冊単位・
                // エントリ単位の両方で繰り返し呼ぶため）。ここで scan を呼び終えるまでの間しか
                // 実際には使わない（scan が return する前に呼び出しは終わる）ので、
                // withoutActuallyEscaping で安全にブリッジする。
                try await withoutActuallyEscaping(isCancelled) { escapableIsCancelled in
                    let report = try await FullIntegrityScanner.scan(
                        database: lib.db, mode: mode,
                        deps: Self.checkingStoredPaths(
                            FullIntegrityScanner.liveDependencies(libraryBundleURL: lib.bundleURL,
                                                                  userExtensions: self.config.userExtensions()),
                            servedBundles: servedBundles),
                        progress: { d, t in progress(d, t) },
                        isCancelled: escapableIsCancelled)
                    return report.scanned
                }
            }
            return started ? HTTPResponse.Status.accepted : HTTPResponse.Status.conflict
        }
        // G14: リモートサイドバーの安定件数（ライブラリ総数・最近件数）。scope 非依存。read で可。
        api.get("libraries/:lib/counts") { request, context in
            let lib = try await resolver.resolveLibrary(request, context)
            let recentDays = ((try? lib.db.getLibrarySetting(key: "recent_days")) ?? nil).flatMap { Int($0) } ?? 14
            let libraryTotal = (try? lib.db.fetchBookCount()) ?? 0
            let recentCount = (try? lib.db.fetchRecentBookCount(days: recentDays)) ?? 0
            return LibraryCountsDTO(libraryTotal: libraryTotal, recentCount: recentCount, recentDays: recentDays)
        }
        // A2: グローバル取り込み既定の取得（庫非依存・R 可）。サーバ canonical（UserDefaults）。
        // context を見ない: 中身は秘密でなく、認証が通った主体なら（書庫を限ったグラントでも）読めてよい。
        api.get("import-config") { _, _ in
            GlobalImportConfigDTO(
                autoClassifyEnabled: ImportDefaults.globalAutoClassify(), thickBookThreshold: ImportDefaults.globalThickThreshold(),
                preferEPUBTitle: ImportDefaults.globalPreferEPUBTitle())
        }
        // A2: グローバル取り込み既定の更新（庫非依存・admin）。
        api.put("import-config") { request, context in
            try context.requireAdmin()
            // 全書庫に効く既定なので、書庫を限ったグラントには変えさせない（全書庫の admin だけ）。
            guard context.scope == .all else { throw HTTPError(.forbidden) }
            let dto = try await request.decode(as: GlobalImportConfigDTO.self, context: context)
            ImportDefaults.setGlobalAutoClassify(dto.autoClassifyEnabled)
            ImportDefaults.setGlobalThickThreshold(dto.thickBookThreshold)
            // G54-S4 Task 7: preferEPUBTitle も他の 2 項目と同じ扱い（サーバ canonical を UserDefaults に書く）。
            ImportDefaults.setGlobalPreferEPUBTitle(dto.preferEPUBTitle)
            return GlobalImportConfigDTO(
                autoClassifyEnabled: ImportDefaults.globalAutoClassify(), thickBookThreshold: ImportDefaults.globalThickThreshold(),
                preferEPUBTitle: ImportDefaults.globalPreferEPUBTitle())
        }
        // A2: 本のパス再リンク（admin）。relinkBook で path 更新＋ハッシュ NULL 化。
        api.post("libraries/:lib/books/:id/relink") { [self] request, context in
            try context.requireAdmin()
            // G64: 拡張子の一覧は 1 回の要求で 1 回だけ読む（判定・表紙・ページ数を同じ一覧で作る）。
            let userExtensions = config.userExtensions()
            let bookID = try context.parameters.require("id", as: Int.self)
            let lib = try await resolver.resolveLibrary(request, context)
            guard config.allowsPathOperations() else { throw Self.pathOperationsDisabled() }
            guard ((try? lib.db.fetchBook(id: bookID)) ?? nil) != nil else { throw HTTPError(.notFound) }
            let body = try await request.decode(as: RelinkRequest.self, context: context)
            guard !body.newPath.isEmpty else { throw HTTPError(.badRequest) }
            // 差し替え先は、実在する本（ファイルまたはフォルダ本）で、どのライブラリのパッケージの中でもないこと。
            // 共有の口では、さらに許可ルート（監視フォルダ・本の親）より真に下であること。
            // 127.0.0.1 の口（ローカル制御）はルートを見ない。DB には送られた値をそのまま書く。
            // ルートはほかの確かめを通った後で作る（本の一覧を読むため）。
            let localControl = config.enableLocalLibraryControl
            let servedBundles = await dataSource.servedBundleURLs()
            guard await BookFileGuard.relinkTargetIsAcceptable(
                newPath: body.newPath, rootsProvider: { localControl ? nil : allowedRestoreRoots(lib: lib) },
                servedBundles: servedBundles, userExtensions: userExtensions) else {
                throw Self.pathNotAcceptable()
            }
            try lib.db.relinkBook(id: bookID, newPath: body.newPath)
            // G21 #5: relink はファイルが別物になったということなので、自動表紙は作り直し、
            // ページ数も新しいファイルの実数に更新する（smoke A10: 表紙とページ数だけ旧のまま問題）。
            // 手動指定・外部表紙は温存する。失敗しても relink 自体は成功扱いにする。
            if let updatedRow = (try? lib.db.fetchBook(id: bookID)) ?? nil {
                if !CoverSource.isExternal(updatedRow.coverImageName) {
                    _ = try? await Self.regenerateThumbnail(
                        bookID: updatedRow.id, sourceURLPath: updatedRow.path,
                        preferredName: updatedRow.coverImageName, bundleURL: lib.bundleURL, db: lib.db,
                        userExtensions: userExtensions, servedBundles: servedBundles)
                }
                // G26 Codex Important #2: relink 先が破損していると `pageCount` は打ち切り値
                // （40 ページ本を差し替えたつもりで 13）になる。relink は**まさに**ユーザーが
                // 差し替え先を指し示す操作なので、ここを素通ししたら「壊れた読みから出た数値は
                // 記録しない」という規則が最も要る場所で破れる。ビューア/取込経路と同じ
                // `TruncatedReadPolicy.pageCountToWrite` を通す（nil＝書かない。修復後に
                // 次回オープンの収束処理が正しい値を入れる）。
                if let source = BookFileGuard.openableURL(for: updatedRow, servedBundles: servedBundles),
                   let content = try? BookContentFactory.make(path: source.path, userExtensions: userExtensions),
                   let n = try? await content.pageCount,
                   let pages = TruncatedReadPolicy.pageCountToWrite(
                       livePageCount: n, truncated: await content.damageNote != nil) {
                    try? lib.db.updateBookPages(id: updatedRow.id, newPages: pages)
                }
            }
            self.notifyStructureChanged(lib.uuid)
            return HTTPResponse.Status.noContent
        }
        // A2: 重複スキャン（RW・content_hash を計算/キャッシュしグループ返却）。
        api.post("libraries/:lib/duplicates/scan") { [self] request, context in
            try context.requireEdit()
            let lib = try await resolver.resolveLibrary(request, context)
            return try await withLibraryScan(lib) {
                let books = (try? lib.db.fetchAllBooks()) ?? []
                let servedBundles = await dataSource.servedBundleURLs()
                let fm = FileManager.default
                var sizes: [(id: Int, size: Int64)] = []
                var meta: [Int: (url: URL, size: Int64, mtime: Double)] = [:]
                var missingCount = 0
                for b in books {
                    guard b.path != nil else { continue }
                    // ライブラリのパッケージの中を指す行は候補にしない（ハッシュを取らない）。読むのは確かめた実体。
                    guard let source = BookFileGuard.openableURL(for: b, servedBundles: servedBundles) else { continue }
                    let p = source.path
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: p, isDirectory: &isDir) else { missingCount += 1; continue }
                    if isDir.boolValue { continue }
                    let attrs = try? fm.attributesOfItem(atPath: p)
                    let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                    let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                    sizes.append((b.id, size)); meta[b.id] = (source, size, mtime)
                }
                let candidateCount = sizes.count
                let need = DuplicateFinder.idsNeedingHash(sizes: sizes)
                let byID = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0) })
                var toHash: [Int] = []
                for id in need {
                    guard let m = meta[id], let b = byID[id] else { continue }
                    if let h = b.contentHash, !h.isEmpty, b.fileSize == m.size, b.fileMtime == m.mtime { continue }
                    toHash.append(id)
                }
                var hashedCount = 0
                for id in toHash {
                    guard let m = meta[id] else { continue }
                    if let hash = try? ContentHasher.sha256(ofFileAt: m.url) {
                        try? lib.db.updateBookContentHash(id: id, hash: hash, size: m.size, mtime: m.mtime)
                        hashedCount += 1
                    }
                }
                let fresh = (try? lib.db.fetchAllBooks()) ?? books
                let g = DuplicateFinder.groups(fresh, ignoring: [])
                func toDTO(_ groups: [DuplicateGroup]) -> [DuplicateGroupDTO] {
                    groups.map { grp in
                        DuplicateGroupDTO(kind: grp.kind == .exact ? "exact" : "possibleSeriesVolume",
                                          key: grp.key, members: grp.members.map { makeBookListItemDTO(from: $0) })
                    }
                }
                return DuplicateScanReply(exact: toDTO(g.exact), possible: toDTO(g.possible),
                                          candidateCount: candidateCount, hashedCount: hashedCount, missingCount: missingCount)
            }
        }
        // 整合性検査（G27a）。結果は book_integrity に永続化されるので、
        // summary / list は再スキャンなしで何度でも呼べる。
        api.get("libraries/:lib/integrity/summary") { request, context in
            let lib = try await resolver.resolveLibrary(request, context)
            let s = try lib.db.integritySummary()
            // 2026-08-08 smoke フィードバック: 最終検査時刻をあわせて返す（DTOs.swift の
            // `IntegritySummaryReply.lastScanAt`/`lastScanAtKnown` 参照）。`integrityLastCheckedAt()`
            // は `book_integrity` 全体の `checked_at` 最大値で、1 件も検査していなければ nil。
            let lastScanAt = try lib.db.integrityLastCheckedAt()
            return IntegritySummaryReply(checked: s.checked, unchecked: s.unchecked,
                                         damaged: s.damaged, degraded: s.degraded,
                                         unsupported: s.unsupported,
                                         lastScanAt: lastScanAt)
        }

        api.get("libraries/:lib/integrity/list") { request, context in
            let lib = try await resolver.resolveLibrary(request, context)
            let raw = request.uri.queryParameters.get("status") ?? "damaged"
            guard let status = IntegrityStatus(rawValue: raw) else {
                throw HTTPError(.badRequest, message: "unknown integrity status: \(raw)")
            }
            let items = try lib.db.integrityRecords(status: status).map { book, rec in
                // このエンドポイントは requireEdit しておらず read tier でも読めるため、path は返さず
                // basename だけを返す（本の詳細が path を返すのはローカル制御の口の admin だけで、共有の口では返さない）。
                IntegrityItemDTO(bookID: book.id, title: book.title,
                                 filename: book.path.map { ($0 as NSString).lastPathComponent },
                                 status: rec.status.rawValue, checkedAt: rec.checkedAt,
                                 entryCount: rec.entryCount, badEntries: rec.badEntries,
                                 degraded: rec.isDegraded)
            }
            return IntegrityListReply(items: items)
        }

        api.post("libraries/:lib/integrity/scan") { [self] request, context in
            try context.requireEdit()
            let lib = try await resolver.resolveLibrary(request, context)
            return try await withLibraryScan(lib) {
                let report = try await QuickIntegrityScanner.scan(
                    database: lib.db,
                    deps: Self.checkingStoredPaths(
                        QuickIntegrityScanner.liveDependencies(
                            archiveExtractor: LibarchiveCoverExtractor(),
                            folderExtractor: FolderCoverExtractor(),
                            userExtensions: config.userExtensions()),
                        servedBundles: await dataSource.servedBundleURLs()))
                // Important fix: 他の ~20 個の変更系ルートと違い、この経路だけ通知が無く、
                // book.pages/file_size を書いても開いている GUI ウィンドウ・SSE クライアントは
                // 再読込するまで空欄のまま残っていた。ページ数はメタデータ単位の変更ではなく
                // 候補全体（最大で「pages 未取得」の本すべて）への一括書き込みなので、
                // stamp 一括適用（1 冊ずつ notifyBookChanged）ではなく、既存行を一括で入れ替える
                // 一括操作（books 一括追加 / restore 等）と同じ構造レベルの notifyStructureChanged
                // を選ぶ（永続化に 1 件でも成功していれば通知する）。
                if report.scanned > report.persistenceFailures {
                    notifyStructureChanged(lib.uuid)
                }
                return IntegrityScanReply(
                    scanned: report.scanned,
                    ok: report.byStatus[.ok] ?? 0,
                    damaged: report.byStatus[.damaged] ?? 0,
                    empty: report.byStatus[.empty] ?? 0,
                    missing: report.byStatus[.missing] ?? 0,
                    unsupported: report.byStatus[.unsupported] ?? 0,
                    pagesUpdated: report.pagesUpdated,
                    persistenceFailures: report.persistenceFailures)
            }
        }

        // 同一シリーズの隣接巻（次/前）。サーバは全カタログを持つので未 DL でも真の隣接巻を返す。
        // 該当なしは book == nil（常に 200）。
        api.get("libraries/:lib/books/:id/adjacent") { request, context in
            let (lib, row) = try await resolver.resolveBook(request, context)
            let dir = request.uri.queryParameters.get("dir") ?? ""
            let sibling: BookRow?
            switch dir {
            case "next": sibling = try lib.db.nextVolumeInSeries(after: row)
            case "prev": sibling = try lib.db.prevVolumeInSeries(before: row)
            default: throw HTTPError(.badRequest)
            }
            let dto = sibling.map { s in
                makeBookListItemDTO(from: s)
                    .withLastPage((try? lib.db.loadViewerState(bookID: s.id))?.lastPage)
            }
            return AdjacentVolumeReply(book: dto)
        }
        // 表紙画像（ETag + immutable キャッシュ・If-None-Match で 304）。
        // ETag は表紙ファイル自身の mtime+size 由来（表紙差し替えを追跡 — 引き継ぎ(1)）。
        // 304 判定は Data(contentsOf:) の前に行う（一致時はバイト読込を省く — 4.1a Minor 解消）。
        // 表紙の画像が無ければ 404（ETag は表紙の画像からだけ作る。本のファイルは見ない）。
        // ?maxw= が指定された場合は ETag に幅を織り込み、縮小バイトを返す（4.1c）。
        // 縮小するときだけ順番待ちに通す。404・304 と、縮小しない表紙は待たない。
        api.get("libraries/:lib/books/:id/cover") { [self] request, context in
            let maxw = request.uri.queryParameters.get("maxw", as: Int.self)
            /// 今の表紙から応答を作る（待った後は、解決し直した書庫と本で最初から作る）。
            @Sendable func respond(_ lib: ServedLibrary, _ row: BookRow) throws -> Response {
                let url = coverURL(bundleURL: lib.bundleURL, bookID: row.id)
                guard let baseETag = thumbnailETag(url: url, bookID: row.id) else { throw HTTPError(.notFound) }
                let etag = maxwETag(baseETag, maxw: maxw)
                if request.headers[.ifNoneMatch] == etag { return Response(status: .notModified) }
                guard var data = try? Data(contentsOf: url) else { throw HTTPError(.notFound) }
                if let maxw, maxw > 0 { data = config.transcoder.scaled(data, maxWidth: maxw) }
                // Finding 1: books.js の coverURL は `?v=<coverVersion>` に thumbnailETag（クォート除去済み）
                // を載せる。それが現在の baseETag（クォート除去後）と食い違うのは、relink/表紙差し替え後
                // クライアントがまだ古い版の URL を持っている状態 — immutable で焼き付けず no-store にする。
                // v が無い（旧クライアント）ときは today 通り常に immutable。
                // review follow-up Finding 1: native cover 取得はそもそも ?v= を送らないため
                // ここは常に cacheable=true（native 側の追加対応は不要）。web の表紙は fetch で取って
                // メモリのキャッシュに置くが、no-store の応答はそこにも入れない（cover-loader.js・api.js の
                // fetchCoverBlob の noStore）。
                let requestedVersion = request.uri.queryParameters.get("v")
                let cacheable = requestedVersion == nil || requestedVersion == stripETagQuotes(baseETag)
                return cacheableImageResponse(data: data, etag: etag, request: request, cacheable: cacheable)
            }
            let (lib, row) = try await resolver.resolveBook(request, context)
            guard let maxw, maxw > 0 else { return try respond(lib, row) }
            guard let baseETag = thumbnailETag(url: coverURL(bundleURL: lib.bundleURL, bookID: row.id), bookID: row.id) else {
                throw HTTPError(.notFound)
            }
            if request.headers[.ifNoneMatch] == maxwETag(baseETag, maxw: maxw) { return Response(status: .notModified) }
            return try await queuedImage(resolver, request, context) { lib, row in try respond(lib, row) }
        }
        // 本のマニフェスト（ページ数・方向・形式・ETag・ページ単位 override）。
        // direction は実効方向（本ごと override があればその値、なければ config.defaultPageDirection）を
        // 常に返す。null を返さないことで Web リーダーがアプリ設定と同じ既定方向で開く（4.1c）。
        // pageOverrides（G17 T6b）: book_page_layout の全行を page_index(String)→mode で返す。
        // 1 件も無ければ nil（旧クライアント互換・ペイロード節約）。
        // pageCount は pages/:n と同じ BookContentCache から取る（BookContentFactory.make を毎回
        // 呼ぶと常に「今の実ファイル」を見るため、キャッシュ済みの古い FolderBookContent を
        // 返す pages/:n と食い違い、manifest が advertise した末尾ページが 404 になる回帰があった。
        // 実機 smoke で id=19 のフォルダブックにて再現・詳細は effectiveFileStat のコメント参照）。
        api.get("libraries/:lib/books/:id/manifest") { [self] request, context in
            _ = try await resolver.resolveBook(request, context)
            return try await queuedImage(resolver, request, context) { lib, row in
                // G64: `format` はサーバの一覧で決めた種類（archive・image・video・text。新しい値は足さない）。
                // content を作ったのと同じ 1 回のスナップショットで分類する（下の contentAndETag が返す）。
                // Finding 2: content と etag を同じ 1 回の effectiveFileStat 呼び出しから得る
                // （content(for:) の後で独立に bookETag(for: row) を呼び直すと、フォルダ本では
                // その間にディレクトリが変化しうるため、advertise する版と実際の pageCount が
                // 食い違う可能性があった）。
                let servedBundles = await dataSource.servedBundleURLs()
                let (content, etag, userExtensions) = try await notFoundWhenRefused {
                    try await contentCache.contentAndETag(for: row, libraryUUID: lib.uuid, servedBundles: servedBundles)
                }
                // 形式は content と同じく、確かめた実体のファイル名で決める（保存された綴りの拡張子ではない）。
                guard let sourcePath = BookFileGuard.openableURL(for: row, servedBundles: servedBundles)?.path else {
                    throw HTTPError(.notFound)
                }
                // 外部ビューアが本ごとの記録の鍵に使う同一性（ViewerBookIdentity のコメント）。
                let bookIdentity = ViewerBookIdentity.value(libraryUUID: lib.uuid, bookID: row.id, dateAdded: row.dateAdded)
                let pageCount: Int
                do {
                    pageCount = try await content.pageCount
                } catch where EPUBManifestFallback.isTextEPUB(path: sourcePath, error: error) {
                    // G48-3: テキスト EPUB。ページ経路は無い。Web は foliate-js、Mac リモートは /file → Washi で開く。
                    let locator = (try? lib.db.loadViewerState(bookID: row.id))?.epubLocatorJSON
                        .flatMap { $0.data(using: .utf8) }
                        .flatMap { try? JSONDecoder().decode(EPUBLocatorDTO.self, from: $0) }
                    return ManifestDTO(
                        pageCount: 0,
                        direction: directionString(row.pageDirection ?? config.defaultPageDirection),
                        format: "epub",
                        etag: etag,
                        epubLocator: locator,
                        bookIdentity: bookIdentity)
                }
                // 外部ビューアが `?pageNames=1` で頼んだときだけ、ページの名前を付ける（`ManifestDTO.pageNames`）。
                // 一覧は pageCount と同じ content の同じ走査の結果なので、数と番号の対応がずれない。
                let pageNames = request.uri.queryParameters.get("pageNames") == "1" ? await content.pageNames : nil
                let overrides = (try? lib.db.loadViewerState(bookID: row.id))?.overrides ?? [:]
                let pageOverrides: [String: Int]? = overrides.isEmpty
                    ? nil
                    : Dictionary(uniqueKeysWithValues: overrides.map { (String($0.key), $0.value) })
                return ManifestDTO(
                    pageCount: pageCount,
                    direction: directionString(row.pageDirection ?? config.defaultPageDirection),
                    format: formatString(BookCategory.classify(path: sourcePath, userExtensions: userExtensions)),
                    etag: etag,
                    pageOverrides: pageOverrides,
                    damageNote: await content.damageNote,
                    bookIdentity: bookIdentity,
                    pageNames: pageNames.flatMap { $0.count == pageCount ? $0 : nil }
                )
            }
        }
        // ページ画像（ハンドルキャッシュ経由・ETag + immutable）。
        // 範囲外 → 404 / 範囲内の描画失敗 → 500（BookContentError.renderFailed 分離・4.1a）。
        // ?maxw= が指定された場合は ETag に幅を織り込み、縮小バイトを返す（4.1c）。
        // ETag は本を開いたときの版から作るので、304 も順番待ちの中で返す。
        api.get("libraries/:lib/books/:id/pages/:n") { [self] request, context in
            _ = try await resolver.resolveBook(request, context)
            let n = try context.parameters.require("n", as: Int.self)
            return try await queuedImage(resolver, request, context) { lib, row in
                // Finding 2: manifest と同じ理由で、content と book 版 ETag を同じ 1 回の stat から得る。
                let servedBundles = await dataSource.servedBundleURLs()
                let (content, bookVersion, _) = try await notFoundWhenRefused {
                    try await contentCache.contentAndETag(for: row, libraryUUID: lib.uuid, servedBundles: servedBundles)
                }
                let maxw = request.uri.queryParameters.get("maxw", as: Int.self)
                let etag = maxwETag(bookVersion + "-p\(n)", maxw: maxw)
                if request.headers[.ifNoneMatch] == etag { return Response(status: .notModified) }
                do {
                    var data = try await content.imageData(at: n)
                    if let maxw, maxw > 0 { data = config.transcoder.scaled(data, maxWidth: maxw) }
                    // Finding 1: reader.js/RemoteBookContent が付ける `?v=` は manifest.etag を
                    // normalizeVersion した値（book レベル・-pN や maxw は含まない）。bookVersion は
                    // まさにその形（クォート付き）なので、比較は stripETagQuotes で正規化して行う。
                    // 食い違えば（relink 直後に古い版の URL がまだ使われている等）immutable で
                    // 焼き付けず no-store にする。v が無ければ today 通り常に immutable。
                    // review follow-up Finding 1: この no-store は HTTP キャッシュ層を無効化する
                    // だけなので、ページ画像は web 側 prefetch.js（fetchPageBlob の cache-control
                    // 判定→putPage スキップ）・native 側 RemoteBookContent.imageData
                    // （RemoteLibraryClient.pageData の no-store 判定→RemotePageCache への
                    // store スキップ）がそれぞれ IndexedDB/RemotePageCache への永続化を止める。
                    let requestedVersion = request.uri.queryParameters.get("v")
                    let cacheable = requestedVersion == nil || requestedVersion == stripETagQuotes(bookVersion)
                    return cacheableImageResponse(data: data, etag: etag, request: request, cacheable: cacheable)
                } catch let e as BookContentError {
                    switch e {
                    case .pageOutOfRange: throw HTTPError(.notFound)
                    case .renderFailed: throw HTTPError(.internalServerError)
                    default: throw HTTPError(.notFound)
                    }
                }
            }
        }
        // 閲覧進行状況の書き込み（last_page）＋ mark-as-read（Mac ビューアとパリティ: unseen=false /
        // play_date=now）。本を mutate するので最後に onBookChanged を発火し Mac UI / 将来のクライアントへ
        // 即時反映させる（4.2a）。viewer フラグ（spread/coverOffset）は触らない。
        //
        // G26 Codex Important #1: 破損アーカイブは「壊れた位置まで読める本」として開くため、
        // Web リーダーの `startUi = min(pageCount, p)` が保存済み位置（例 150）を打ち切り
        // ページ数（例 30）の末尾へクランプし、その 29 をここへ POST してくる。素直に書くと
        // ネイティブ側で `TruncatedReadPolicy` を作る原因になった事故（読書位置の破壊）が
        // そのまま再現する。**クライアントの自己抑制には頼れない**（旧クライアントが居るし、
        // 判定材料の damageNote を持たないクライアントもある）ので、判定はサーバで行う。
        //
        // `restart`（optional・省略＝false）は「ユーザーが明示的に『最初から』を選んだ」という
        // 意思表示。ネイティブの resume シートが `storedLastPage = 0` に落として意思を通すのと
        // 同じことを、保護下限を 0 にすることで行う。**page == 0 からは推測しない** —
        // page 0 は単に 1 ページ目でもあるため、破損本の 1 ページ目を表示しただけで
        // 保存位置が消える（Codex の指摘どおり）。旧クライアントはキーを送らないので
        // 従来どおり保護される（保護しすぎる側に倒れるので安全）。
        api.post("libraries/:lib/books/:id/progress") { [self] request, context in
            var (lib, row) = try await resolver.resolveBook(request, context)
            let body = try await request.decode(as: ProgressRequestBody.self, context: context)
            guard body.page >= 0 else { throw HTTPError(.badRequest) }
            func storedLastPage(_ lib: ServedLibrary, _ row: BookRow) -> Int {
                body.restart == true ? 0 : ((try? lib.db.loadViewerState(bookID: row.id))?.lastPage ?? 0)
            }
            var page = body.page
            // 前進書き込み（大多数）では打ち切りか否かで結果が変わらない。破損判定は
            // アーカイブ全走査を伴いうるので、結果に効く場合だけ払う（判断自体は policy 側）。
            // 払うときは順番待ちに通す。断られたら何も書かずに 503 を返す（「本を開けない」とは扱わない）。
            if TruncatedReadPolicy.truncationAffectsLastPage(
                currentPage: body.page, storedLastPage: storedLastPage(lib, row)) {
                (lib, row, page) = try await queuedImage(resolver, request, context) { lib, row in
                    let truncated: Bool
                    do {
                        let content = try await contentCache.content(
                            for: row, libraryUUID: lib.uuid, servedBundles: await dataSource.servedBundleURLs())
                        truncated = await content.damageNote != nil
                    } catch let error as CancellationError {
                        throw error
                    } catch {
                        // 中身を開けない（ファイル欠損等）＝打ち切りかどうか確かめられない。
                        // 保存位置を壊す側ではなく守る側へ倒す。
                        truncated = true
                    }
                    // 待つ間・開く間に先へ進んだ位置を戻さないよう、保存済みの位置は最後に読み直す。
                    return (lib, row, TruncatedReadPolicy.lastPageToPersist(
                        currentPage: body.page, storedLastPage: storedLastPage(lib, row), truncated: truncated))
                }
            }
            try lib.db.updateLastPage(bookID: row.id, lastPage: page)
            try lib.db.markAsRead(bookID: row.id, at: Date())
            config.onBookChanged?(lib.uuid, row.id)
            return HTTPResponse.Status.ok
        }
        // G60: 本専用の読み取りトークン。対応した外部ビューアへ参照ファイルで渡す（spec §5.2）。
        // 発行できるのはその本を読める接続（read 以上・scope 内・施錠庫は解錠済み）。scope 外は他のルートと同じく 404。
        // 本専用トークン自身はこのルートに来られない（BearerAuthMiddleware が 403 にする）。
        api.post("libraries/:lib/books/:id/viewer-token") { [viewerTokens = config.viewerTokens, issuer = config.viewerTokenIssuer] request, context in
            guard let viewerTokens else { throw HTTPError(.notImplemented) }
            // 多層防御: 本専用トークンの接続は、許可リストに加えてここでも断る（別のトークンを増やせない）。
            guard context.viewerBook == nil else { throw HTTPError(.forbidden) }
            let (lib, row) = try await resolver.resolveBook(request, context)
            // 施錠庫は resolveBook が**検証した**書庫トークンの世代（解錠に使ったパスワード）に結び付ける。
            // currentLockCredential() を読み直すと、検証とこの行の間のパスワード変更をすり抜ける（G25d と同じ誤り）。
            let lockCredential: String?
            if lib.isLocked {
                guard let presented = libraryToken(from: request),
                      let verified = await tokenStore.credential(for: presented, libraryUUID: lib.uuid,
                                                                 principal: context.libraryPrincipal) else {
                    throw LibraryAccessError.locked
                }
                lockCredential = verified
            } else {
                lockCredential = nil
            }
            // グラントで認証した接続なら、そのグラントに結び付ける（グラントの削除で失効・作者の決定）。
            // 固定トークンの経路（grantID == "legacy"）は結び付けない。
            let issuedByGrantID: String? = context.grantID == "legacy" ? nil : context.grantID
            // Fixed-token connections are counted per presented token; grants per grant id.
            let issuerBucket: String?
            if context.grantID == "legacy" {
                let header = request.headers[.authorization] ?? ""
                let presented = header.hasPrefix("Bearer ") ? String(header.dropFirst("Bearer ".count)) : header
                issuerBucket = ViewerTokenStore.fixedTokenBucket(presented)
            } else {
                issuerBucket = nil
            }
            // 本の印に結び付ける（本の番号が使い回されても、別の本には効かない・Codex P1）。
            let issued = viewerTokens.issue(
                libraryUUID: lib.uuid, bookID: row.id, bookStamp: ViewerTokenRecord.bookStamp(dateAdded: row.dateAdded),
                issuer: issuer, lockCredential: lockCredential, issuedByGrantID: issuedByGrantID,
                issuerBucket: issuerBucket)
            // 発行したトークンは共有キャッシュ・ブラウザに残さない。
            return EditedResponse(
                headers: [.cacheControl: "no-store"],
                response: ViewerTokenReply(token: issued.token, expiresAt: issued.record.expiresAt,
                                           tokenID: issued.record.id))
        }
        // G60 v3: 本専用トークンが使われたか（spec §5.7）。読めるのは発行した主体だけ（同じグラント、
        // 固定トークンの経路なら "legacy" 同士）で、その書庫が今の scope に入っていること。
        // 応答に本の中身は無いので、施錠庫でも書庫のトークンは求めない。
        api.get("viewer-tokens/:tokenID") { [viewerTokens = config.viewerTokens, issuer = config.viewerTokenIssuer] _, context in
            guard let viewerTokens else { throw HTTPError(.notImplemented) }
            // 多層防御: 本専用トークンの接続は、許可リスト（ViewerTokenRoutes）に加えてここでも断る。
            guard context.viewerBook == nil else { throw HTTPError(.forbidden) }
            let tokenID = try context.parameters.require("tokenID")
            // 別の口で発行したものは、この口では「知らない」（発行先の区別と同じ扱い）。
            guard let record = viewerTokens.record(id: tokenID), record.issuer == issuer else {
                throw HTTPError(.notFound)
            }
            guard (record.issuedByGrantID ?? "legacy") == context.grantID else { throw HTTPError(.forbidden) }
            guard context.scope.allows(record.libraryUUID) else { throw HTTPError(.forbidden) }
            return EditedResponse(
                headers: [.cacheControl: "no-store"],
                response: ViewerTokenStatusReply(firstUsedAt: record.firstUsedAt, viewer: record.viewer))
        }
        // G60 v3（spec §5.8・試用）: リモートの本の中継（127.0.0.1 の口だけ）。中継の鍵（その relayID のもの）で来た
        // 要求を、リモートの鍵を付けてリモートのサーバへ取り次ぐ。BearerAuthMiddleware が中継の鍵を中継の道だけに通す。
        // 多層防御: init の precondition に加えて、ここでも発行先が `.localEndpoint` のときだけ生やす。
        if let relay = config.viewerRelay, config.viewerTokenIssuer == .localEndpoint {
            api.get("relay/:relayID/manifest") { request, context in
                try await ViewerRelayForwarder.handle(request, context, remotePath: "manifest", relay: relay)
            }
            api.get("relay/:relayID/cover") { request, context in
                try await ViewerRelayForwarder.handle(request, context, remotePath: "cover", relay: relay)
            }
            api.get("relay/:relayID/pages/:n") { request, context in
                let n = try context.parameters.require("n", as: Int.self)
                // G60 §5.9: maxw の無い（内蔵の幅の）ページは、内蔵ビューアと分け合うキャッシュから返す。
                return try await ViewerRelayForwarder.handlePage(request, context, page: n, relay: relay)
            }
            api.post("relay/:relayID/progress") { request, context in
                try await ViewerRelayForwarder.handle(request, context, remotePath: "progress", relay: relay)
            }
        }
        // G48-2: EPUB の読書位置。画像本の /progress と同じく後勝ちで保存し既読化する。
        api.post("libraries/:lib/books/:id/epub-progress") { [config] request, context in
            let (lib, row) = try await resolver.resolveBook(request, context)
            let body = try await request.decode(as: EPUBLocatorDTO.self, context: context)
            let clamped = EPUBLocatorDTO(spine: max(0, body.spine), progress: min(1, max(0, body.progress)), cfi: body.cfi, engine: body.engine)
            let json = String(decoding: try JSONEncoder().encode(clamped), as: UTF8.self)
            try lib.db.updateEPUBLocator(bookID: row.id, json: json)
            try lib.db.markAsRead(bookID: row.id, at: Date())
            config.onBookChanged?(lib.uuid, row.id)
            return HTTPResponse.Status.ok
        }
        // ページ方向の書き戻し（Web リーダーでの変更を本ごと DB に反映・4.1c F2b）。
        api.post("libraries/:lib/books/:id/direction") { [self] request, context in
            let (lib, row) = try await resolver.resolveBook(request, context)
            let body = try await request.decode(as: DirectionRequestBody.self, context: context)
            let dir: PageDirection?
            switch body.direction {
            case "rtl": dir = .rightToLeft
            case "ltr": dir = .leftToRight
            case nil, "": dir = nil
            default: throw HTTPError(.badRequest)
            }
            try lib.db.updatePageDirection(bookID: row.id, direction: dir)
            self.notifyBookChanged(lib.uuid, row.id)
            return HTTPResponse.Status.ok
        }
        // G17 T6b: 特定ページの単頁/見開き override の書き戻し（Web リーダー/ネイティブ remote-client 共用）。
        // RW 専用（direction と異なりページ表示の恒久的な構造変更のため metadata 相当の権限を要求する）。
        // body: {page: Int, mode: Int?}（mode 省略 or null でクリア＝自動判定に戻す）。
        api.post("libraries/:lib/books/:id/page-layout") { [self] request, context in
            try context.requireEdit()
            _ = try await resolver.resolveBook(request, context)
            let body = try await request.decode(as: PageLayoutRequestBody.self, context: context)
            guard body.page >= 0 else { throw HTTPError(.badRequest) }
            if let mode = body.mode {
                guard mode == 0 || mode == 1 else { throw HTTPError(.badRequest) }
            }
            // ページ範囲は下限だけでなく上限も検証する。上限未チェックだと edit 権限で範囲外
            // index の book_page_layout 行を無制限に溜められ、manifest も肥大化する（G17 Codex Medium）。
            let (lib, row, pageCount) = try await queuedImage(resolver, request, context) { lib, row in
                let servedBundles = await dataSource.servedBundleURLs()
                let content = try await notFoundWhenRefused {
                    try await contentCache.content(for: row, libraryUUID: lib.uuid, servedBundles: servedBundles)
                }
                return (lib, row, try await content.pageCount)
            }
            guard body.page < pageCount else { throw HTTPError(.badRequest) }
            try lib.db.setPageOverride(bookID: row.id, page: body.page, mode: body.mode)
            self.notifyBookChanged(lib.uuid, row.id)
            return HTTPResponse.Status.ok
        }
        // 4.2c-9: レート更新（role 不問＝R でも可・共有評価）。0–5 検証。本を mutate するので onBookChanged。
        api.post("libraries/:lib/books/:id/rating") { [self] request, context in
            let (lib, row) = try await resolver.resolveBook(request, context)
            let body = try await request.decode(as: RatingRequestBody.self, context: context)
            guard (0...5).contains(body.rating) else { throw HTTPError(.badRequest) }
            try lib.db.setRating(bookID: row.id, rating: body.rating)
            self.notifyBookChanged(lib.uuid, row.id)
            return HTTPResponse.Status.ok
        }
        // 4.2c-9: 未読(unseen)更新（role 不問＝R でも可・共有閲覧状態）。
        api.post("libraries/:lib/books/:id/unseen") { [self] request, context in
            let (lib, row) = try await resolver.resolveBook(request, context)
            let body = try await request.decode(as: UnseenRequestBody.self, context: context)
            var patch = BookPatch()
            patch.unseen = body.unseen
            try lib.db.updateBook(id: row.id, patch: patch)
            self.notifyBookChanged(lib.uuid, row.id)
            return HTTPResponse.Status.ok
        }
        // 原本ファイルの一括ダウンロード（4.2 オフライン機能の土台）。全体を読み込まず、小分けに送る。
        api.get("libraries/:lib/books/:id/file") { [config, dataSource, limits = loadControl.limits] request, context in
            let (lib, row) = try await resolver.resolveBook(request, context)
            // 返すのは、確かめた実体が通常のファイルで本として読めるときだけ（パッケージの中・ディレクトリ・
            // 本として読めないファイルは 404）。content-type は確かめた実体のファイル名、ETag は保存された行から作る。
            guard let source = await BookFileGuard.downloadableURL(
                      for: row, servedBundles: await dataSource.servedBundleURLs(),
                      userExtensions: config.userExtensions()) else {
                throw HTTPError(.notFound)
            }
            let file = try FileBodyStreamer(url: source, chunkBytes: limits.fileChunkBytes)
            var headers = HTTPFields()
            // G48-3: EPUB は application/epub+zip（Web/Mac 双方が MIME で拡張子非依存に判定できるように）。
            headers[.contentType] = source.pathExtension.lowercased() == "epub"
                ? "application/epub+zip" : "application/octet-stream"
            headers[.eTag] = bookETag(for: row)
            // 施錠した書庫の本体は、受け取った側（ブラウザ・中継）に保存させない。
            // 判定は resolver が DB から読んだ施錠の状態（返した書庫の isLocked）で行う。
            if lib.isLocked { headers[.cacheControl] = "no-store" }
            return Response(status: .ok, headers: headers, body: file.responseBody())
        }
        // G8a: ライブ同期 SSE。接続トークンの scope で絞ったイベントをストリームする。
        // イベント本流とハートビートを 1 本の AsyncStream<ByteBuffer> に合流させる。購読は応答の本体が持ち、
        // 本体が終わる・失敗する・始まらずに捨てられると解除される（`EventSubscription`）。
        api.get("events") { [eventHub, eventHeartbeat, limits = loadControl.limits, grantsProvider = effectiveGrantsProvider] _, context in
            guard let subscription = await EventSubscription(hub: eventHub, scope: context.scope,
                                                             principal: context.loadPrincipal) else {
                throw limitError(.busy, retryAfter: limits.retryAfterSeconds)
            }
            // 接続時に認証された principal（grant id）と scope を保持し、ハートビート毎に再検証する
            // （C-③a・長寿命接続の即時失効反映）。
            //
            // G23 (#9/#10) Codex High #1: 以前はリクエストから**生のトークン文字列**を取り出して
            // 保持し、ハートビートで grant token と直接比較していた。クエリに載るのが短命
            // セッショントークンになった今、その比較は必ず失敗し、**約 5 秒ごとに切断→再接続**を
            // 繰り返していた。ミドルウェアが解決済みの `grantID` を使えば、トークンの種類に依存せず
            // 判定できる。秘密トークンを長寿命 Task に保持しなくて済む副次的な利点もある。
            //
            // あわせて `config.grantsProvider` ではなく `effectiveGrantsProvider` をキャプチャする。
            // 前者だと `grantRepository` 単独構成で grant 失効が既存 SSE に反映されない（同 High #1）。
            let subscribedGrantID = context.grantID
            let subscribedScope = context.scope
            var headers = HTTPFields()
            headers[.contentType] = "text/event-stream"
            headers[.cacheControl] = "no-cache"
            headers[.connection] = "keep-alive"
            // 送り待ちがあふれたら（心拍も数える）、溜めた分を送って流れを終える。クライアントは張り直して読み直す。
            // 2 つの Task は本体の中で始める。本体が始まる前の通知は、購読の送り待ちに残っている。
            return Response(status: .ok, headers: headers, body: ResponseBody { writer in
                let (frames, cont) = AsyncStream<ByteBuffer>.makeStream(
                    bufferingPolicy: .bufferingOldest(limits.eventBuffer))
                // The group ends only after both tasks have ended, whether the body finishes or throws.
                try await withThrowingTaskGroup(of: Void.self) { group in
                    defer { group.cancelAll() }
                    // イベント → SSE フレーム
                    group.addTask {
                        for await ev in subscription.events {
                            guard cont.yieldOrFinish(ByteBuffer(string: ev.sseFrame())) else { return }
                        }
                        cont.finish()
                    }
                    // ~5s ハートビート（プロキシ/中間機器によるアイドル切断を防ぐ）。
                    // G14 reconnect fix: 5s ハートビートでクライアントの有限アイドルタイムアウト(12s)未満に保ち、
                    // 生存中の接続を維持しつつ、死んだ/到達不能サーバは早期にタイムアウト検知される。
                    // グラントモードでは同時に grant の現存/scope を再検証し、失効・scope 変更を検知したら
                    // ストリームを終了する（client は再接続時に BearerAuthMiddleware で 401 を受け取り停止する）。
                    group.addTask {
                        while !Task.isCancelled {
                            try? await Task.sleep(for: eventHeartbeat)
                            if let grantsProvider {
                                if !liveConnectionStillAuthorized(grantID: subscribedGrantID,
                                                                  subscribedScope: subscribedScope,
                                                                  grants: grantsProvider()) {
                                    cont.finish()
                                    break
                                }
                            }
                            guard cont.yieldOrFinish(ByteBuffer(string: ": ping\n\n")) else { break }
                        }
                    }
                    try await writer.write(frames)
                    try await writer.finish(nil)
                }
            })
        }
        // G27b Task7: ローカル制御専用のライブラリ開閉（127.0.0.1 限定・共有サーバには絶対に出さない）。
        //
        // 任意パスを開ける API は実質的なファイルシステム探索になる。既存の `api`（/api/v1）group には
        // **絶対に**混ぜず、独立した `local` group として、config.enableLocalLibraryControl が true の
        // ときだけ登録する。ServerController（共有サーバ）はこのフラグを立てないため、buildApplication()
        // はこのブロック自体を実行せず、ルートが router に一切存在しない ―― 共有サーバ側では
        // BearerAuthMiddleware の 401/403 にすら到達せず 404 になる（ルート不在が唯一かつ最終的な
        // ゲート。tier チェックだけに頼らない ―― 将来 tier 昇格の穴が空いても共有サーバには出ない）。
        //
        // 認証自体は多層防御として api group と同じ BearerAuthMiddleware（adminTier）を適用する
        // （LocalControlController は adminTier: true で構成しているため、提示した RW トークンが
        // そのまま admin として扱われる・grants CRUD と同じ扱い）。
        if config.enableLocalLibraryControl {
            let local = router.group("local")
                .add(middleware: BearerAuthMiddleware(
                    token: config.token, editToken: config.editToken, adminTier: config.adminTier,
                    grantsProvider: effectiveGrantsProvider, sessionTokenStore: sessionTokenStore,
                    // G60: 本専用トークンだけの口では、仮にこのルートがあっても CLI のトークンを通さない。
                    acceptsPrincipalTokens: config.acceptsPrincipalTokens,
                    acceptsQueryCredential: config.acceptsQueryCredential))
            // 書庫を path に持つ道の門。施錠した書庫は /api/v1 と同じ門を通す（書庫の鍵が無ければ 403。
            // scope の外・配っていない書庫は 404）。
            let requireServedLibrary: @Sendable (String, Request, LibraryRequestContext) async throws -> Void = {
                uuid, request, context in
                guard try await resolver.resolve(uuid: uuid, libraryToken: libraryToken(from: request),
                                                 scope: context.scope, principal: context.libraryPrincipal) != nil else {
                    throw HTTPError(.notFound)
                }
            }
            local.post("libraries/open") { [openLibrary = config.openLibrary] request, context in
                try context.requireAdmin()
                guard let openLibrary else { throw HTTPError(.notImplemented) }
                let body = try await request.decode(as: OpenLibraryRequest.self, context: context)
                do {
                    let uuid = try await openLibrary(URL(fileURLWithPath: body.path))
                    return OpenLibraryReply(uuid: uuid)
                } catch let e as LocalLibraryControlError {
                    switch e {
                    case .invalidPath: throw HTTPError(.badRequest)
                    case .notFound: throw HTTPError(.notFound)
                    case .timeout, .bridgeUnavailable: throw HTTPError(.internalServerError)
                    }
                }
            }
            local.post("libraries/close") { [closeLibrary = config.closeLibrary] request, context in
                try context.requireAdmin()
                guard let closeLibrary else { throw HTTPError(.notImplemented) }
                let body = try await request.decode(as: CloseLibraryRequest.self, context: context)
                do {
                    try await closeLibrary(body.uuid)
                } catch let e as LocalLibraryControlError {
                    switch e {
                    case .notFound: throw HTTPError(.notFound)
                    // timeout =「閉じろと言ったのに閉じたことを確認できなかった」。
                    // 呼び出し側の入力は正しいので 400 ではなくサーバ側の失敗として返す。
                    // G72 B25⑥: アプリの起動が終わっていないのも同じくサーバ側の事情なので、open と同じ 500。
                    case .timeout, .bridgeUnavailable: throw HTTPError(.internalServerError)
                    case .invalidPath: throw HTTPError(.badRequest)
                    }
                }
                return HTTPResponse.Status.noContent
            }
            // G39: Finder タグ同期の状態確認と手動再照合。
            //
            // **共有サーバには出さない。**タグは「サーバ機のファイル」に付いており、
            // リモートのクライアントからは触れない（spec §6）。加えて再照合は
            // **ユーザーのファイルを書き換える**ので、任意パスを開ける open/close と
            // 同じ扱い（127.0.0.1 限定・admin）にする。
            local.get("libraries/:uuid/finder-tags") { [finderTagSyncStatus = config.finderTagSyncStatus] request, context in
                try context.requireAdmin()
                guard let finderTagSyncStatus else { throw HTTPError(.notImplemented) }
                let uuid = try context.parameters.require("uuid", as: String.self)
                try await requireServedLibrary(uuid, request, context)
                guard let reply = await finderTagSyncStatus(uuid) else { throw HTTPError(.notFound) }
                return reply
            }
            local.put("libraries/:uuid/finder-tags") { [setFinderTagSyncField = config.setFinderTagSyncField] request, context in
                try context.requireAdmin()
                guard let setFinderTagSyncField else { throw HTTPError(.notImplemented) }
                let uuid = try context.parameters.require("uuid", as: String.self)
                try await requireServedLibrary(uuid, request, context)
                let body = try await request.decode(as: FinderTagSyncFieldRequest.self, context: context)
                let raw = body.field?.trimmingCharacters(in: .whitespacesAndNewlines)
                let field: String? = (raw?.isEmpty ?? true) ? nil : raw
                // 知らない列名は弾く。素通しすると `normalize` が nil に落として
                // **同期が静かに切れ、前回同期値まで消える**。
                if let field, !FinderTagSync.syncableFields.contains(field) {
                    throw HTTPError(.badRequest)
                }
                guard let reply = await setFinderTagSyncField(uuid, field) else { throw HTTPError(.notFound) }
                return reply
            }
            local.post("libraries/:uuid/finder-tags/resync") { [resyncFinderTags = config.resyncFinderTags] request, context in
                try context.requireAdmin()
                guard let resyncFinderTags else { throw HTTPError(.notImplemented) }
                let uuid = try context.parameters.require("uuid", as: String.self)
                try await requireServedLibrary(uuid, request, context)
                // **同期が終わるまで待って結果を返す**（12,000 冊で実測 0.4 秒）。
                // 待たずに 202 を返すと、呼び出し側は「何件動いたか」を別経路で
                // 数えるほかなくなり、それは同期の結果ではなく DB の観察になってしまう。
                guard let reply = await resyncFinderTags(uuid) else { throw HTTPError(.notFound) }
                return reply
            }
            // G47: メタデータでファイル名を変える。
            //
            // **共有サーバには出さない。**ユーザーのファイルを書き換えるので
            // Finder タグの再照合と同じ扱い（127.0.0.1 限定・admin）。
            local.post("libraries/:uuid/rename-files") { [renameFiles = config.renameFiles] request, context in
                try context.requireAdmin()
                guard let renameFiles else { throw HTTPError(.notImplemented) }
                let uuid = try context.parameters.require("uuid", as: String.self)
                // 施錠庫の扱いを **/api/v1 の全ルートと同じ規則**に揃える。
                // 有効なライブラリトークンがあれば通し、無ければ resolver が 403 を投げる。
                // GUI の解錠状態（AppState.isUnlocked）に依存しない —— それだと
                // CLI/MCP からは解錠しようがない（トークンを持っていても断られる）。
                try await requireServedLibrary(uuid, request, context)
                let body = try await request.decode(as: RenameFilesRequest.self, context: context)
                // presetID と format の同時指定は弾く。片方を黙って無視すると
                // 「指定したはずの書式と違う名前が付いた」に化ける。
                if body.presetID != nil && body.format != nil { throw HTTPError(.badRequest) }
                guard let reply = await renameFiles(uuid, body) else { throw HTTPError(.notFound) }
                return reply
            }
        }
        // 静的 Web クライアント配信（認証不要 — ペアリング前にアプリ本体を読み込むため）。
        // FileMiddleware はルート未一致（.notFound）時のフォールバックとして働く: ルータ直登録
        // すると buildResponder() 時に NotFoundResponder をラップするため、/api/v1 配下の
        // 既存ルートは各自の stack（BearerAuthMiddleware 等）で処理され FileMiddleware に到達しない
        // （= API 認証はそのまま維持）。/ や /app.js のような未一致パスのみ静的ファイルを返す。
        // ★ルート登録規約: /api/v1 配下の新ルートは必ず `api` group（BearerAuthMiddleware 配下）に
        //   登録すること。router 直登録は無警告の認証バイパスになる（4.1a 最終レビュー指摘(3)）。
        // ★book を mutate する API は DB 書き込み成功後に config.onBookChanged?(lib.uuid, row.id) を
        //   呼ぶこと（リモート変更を Mac UI / 将来のクライアントへ即時反映するため・4.2a）。
        if !config.apiOnly, let webRoot = Bundle.module.url(forResource: "web", withExtension: nil)?.path {
            // Web シェル（html/js/css）は `Cache-Control: no-cache` で毎回再検証させる
            // （ETag で 304/200）。これが無いとブラウザのヒューリスティックキャッシュにより
            // アプリ更新後も古い JS が使われ続け、変更が反映されない（4.2c smoke で顕在化）。
            // 表紙/ページ画像は別ルートで immutable 長期キャッシュ（?v= 版管理）のため影響なし。
            router.add(middleware: FileMiddleware(
                webRoot,
                cacheControl: .init([(MediaType(type: .any), [.noCache])]),
                searchForIndexHtml: true))
        }
        // OpenAPI 仕様 + Redoc アセット配信（認証不要・ライブラリデータを含まない公開仕様）。
        // /openapi.yaml, /docs, /redoc.standalone.js を直接ルート登録し認証バイパスを明示。
        if let openapiDir = Bundle.module.url(forResource: "openapi", withExtension: nil) {
            @Sendable func serveFile(_ fileURL: URL, contentType: String) -> @Sendable (Request, LibraryRequestContext) async throws -> Response {
                { _, _ in
                    guard let data = try? Data(contentsOf: fileURL) else { throw HTTPError(.notFound) }
                    var headers = HTTPFields()
                    headers[.contentType] = contentType
                    headers[values: .cacheControl] = ["no-cache"]
                    return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
                }
            }
            router.get("openapi.yaml", use: serveFile(openapiDir.appendingPathComponent("openapi.yaml"), contentType: "application/yaml"))
            router.get("docs", use: serveFile(openapiDir.appendingPathComponent("docs.html"), contentType: "text/html; charset=utf-8"))
            router.get("redoc.standalone.js", use: serveFile(openapiDir.appendingPathComponent("redoc.standalone.js"), contentType: "application/javascript"))
            if config.apiOnly {
                // API 専用エンドポイント: ルートで Redoc ドキュメントを返す（Web UI は載せない）。
                router.get("/", use: serveFile(openapiDir.appendingPathComponent("docs.html"), contentType: "text/html; charset=utf-8"))
            }
        }
        return router
    }

    /// 4.2c-6b: 選択ページから Thumbnails/<id>/thumbnail.jpg を再生成する（App の CoverRefresher 相当）。
    /// preferredName=nil は自動先頭ページ。
    ///
    /// G21 followup review（Important #1, #2）:
    /// - フォーマット判定は `CoverRefresher.extractCoverData`（AppCore）に委譲する。フォルダ/zip 系に
    ///   加え単独 PDF・単独画像も対応し、真に表紙を作れない形式（動画・epub・txt 等）だけ
    ///   `HTTPError(.badRequest, message:)` を投げる（クライアントが説明できる 4xx。旧実装は
    ///   PDF/単独画像を含め非対応形式をすべて 500 にしていた）。抽出・resize は
    ///   `CoverRefresher` 側で `Task.detached` に包まれており、呼び出し元の actor（App 側の
    ///   MainActor 含む）をブロックしない（re-review Important 指摘）。
    /// - `extractCoverData` の `await`（アーカイブ展開・大きいファイルだと数秒かかりうる）の**後**、
    ///   ファイル書き込みの**直前**に `db.fetchBook` で行を再取得し `CoverSource.isExternal` を
    ///   再確認する。呼び出し側（PUT cover / POST cover/regenerate / relink）はどれも「この行が
    ///   呼び出し開始時点で external でない」ことしか保証しないため、この await の間に
    ///   別クライアントが外部表紙をアップロードすると、初期スナップショットの判定だけでは
    ///   それを上書きしてしまう（Sources/AppCore/CoverCompression.swift:40-44 で一度直した
    ///   whole-library ジョブと同じクラスの不具合）。再確認と書き込みの間に await は無い
    ///   （`simulateRaceBeforeWrite` はテスト専用フックで、既定は no-op）。
    ///
    ///   re-review Critical fix: 「external かつファイルが既に存在する」ときだけ no-op にする
    ///   （ファイル存在チェックを追加）。DELETE は `Thumbnails/<id>` を丸ごと消し、restore は
    ///   行を `@external` のまま再挿入して本関数を呼ぶ（BookRestoreEndpointTests になかった
    ///   経路）。ここでファイル不在なのに external だからと no-op すると、そのブランチが
    ///   意図していた「外部サムネ不在→自動へフォールバックして恒久欠番を防ぐ」動作が死ぬ。
    ///   `PUT /cover-image` は thumbnail を atomic 書き込みした**後**に DB を `@external` にする
    ///   （直下の実装参照）ため、「行が external」は「ファイルが既に存在する」を含意する —
    ///   つまりファイル存在チェックを足しても Important #1 のレースは閉じたままである
    ///   （別クライアントが外部表紙をアップロードした場合、その時点で書き込みも完了済み）。
    /// 整合性の簡易検査が開く本のパスを、開く前の確かめ（`BookFileGuard.openableURL`）に通す。
    /// 断られた行は「ファイルが無い」と同じに扱い、開くのは確かめた実体。分類は保存されたパスのまま。
    static func checkingStoredPaths(_ deps: QuickIntegrityScanner.Dependencies,
                                    servedBundles: [URL]) -> QuickIntegrityScanner.Dependencies {
        let openable: @Sendable (String) -> URL? = { BookFileGuard.openableURL(forPath: $0, servedBundles: servedBundles) }
        return QuickIntegrityScanner.Dependencies(
            categoryOf: deps.categoryOf,
            fileExists: { path in openable(path).map { deps.fileExists($0.path) } ?? false },
            statFile: { path in openable(path).map { deps.statFile($0.path) } ?? (nil, nil) },
            probe: { url in
                guard let target = openable(url.path) else { return .failed(reason: "could not open archive") }
                return await deps.probe(target)
            },
            now: deps.now,
            isUserExtension: deps.isUserExtension)
    }

    /// 整合性の詳細検査が開く本のパスを、開く前の確かめに通す（簡易検査と同じ扱い）。
    static func checkingStoredPaths(_ deps: FullIntegrityScanner.Dependencies,
                                    servedBundles: [URL]) -> FullIntegrityScanner.Dependencies {
        let openable: @Sendable (String) -> URL? = { BookFileGuard.openableURL(forPath: $0, servedBundles: servedBundles) }
        return FullIntegrityScanner.Dependencies(
            categoryOf: deps.categoryOf,
            fileExists: { path in openable(path).map { deps.fileExists($0.path) } ?? false },
            statFile: { path in openable(path).map { deps.statFile($0.path) } ?? (nil, nil) },
            verify: { url, isCancelled in
                guard let target = openable(url.path) else { throw BookContentError.invalidPath(url.path) }
                return try await deps.verify(target, isCancelled)
            },
            now: deps.now,
            libraryReachable: deps.libraryReachable,
            isUserExtension: deps.isUserExtension)
    }

    /// `regenerateThumbnail` の結果。G21 followup Codex review #4 の crop クリア判定に使う。
    /// crop（消えた外部画像用に authored された矩形）は「フォールバックで自動表紙を**実際に
    /// 書いた**」ときだけクリアしてよい。抽出失敗や external 保護 no-op では自動表紙が
    /// 書かれていないため、crop を消すと復元した矩形を根拠なく失うことになる（成功を確認して
    /// から消す＝`.wroteAuto` のときだけ）。
    enum CoverRegenOutcome: Sendable {
        case wroteAuto        // 自動（先頭ページ等）表紙を書いた
        case skippedExternal  // 外部表紙へ切り替わり済み＋ファイル現存で no-op（Important #1 レース保護）
    }

    /// `servedBundles`: 配信中のすべての書庫のバンドル（`bundleURL` は常に加える）。表紙を作る元は
    /// `BookFileGuard.openableURL` で確かめた実体を開く。パスが無ければ 400、確かめで断られたら 404。
    @discardableResult
    static func regenerateThumbnail(
        bookID: Int, sourceURLPath: String?, preferredName: String?, bundleURL: URL, db: Database,
        userExtensions: UserExtensionMap = UserExtensionStore.shared.snapshot,
        servedBundles: [URL] = [],
        simulateRaceBeforeWrite: (@Sendable () async -> Void)? = nil
    ) async throws -> CoverRegenOutcome {
        let cover = try await makeCover(
            sourceURLPath: sourceURLPath, preferredName: preferredName, bundleURL: bundleURL,
            userExtensions: userExtensions, servedBundles: servedBundles)
        await simulateRaceBeforeWrite?()   // テスト専用: 再確認直前に割り込ませるためのフック（本番は常に nil）
        return try writeCover(cover, bookID: bookID, bundleURL: bundleURL, db: db)
    }

    /// 表紙のファイルの目印。外部の表紙を入れ直したかを見分けるのに使う。
    /// サーバの道（`PUT /cover-image`）は atomic に書くので、入れ直すと inode も変わる。
    /// アプリは同じファイルに上書きするので inode は変わらず、更新時刻と大きさで見分ける。
    private struct CoverFileStamp: Equatable {
        let modified: Date?
        let size: Int?
        let inode: Int?

        /// ファイルが無ければ nil。
        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            modified = attributes[.modificationDate] as? Date
            size = attributes[.size] as? Int
            inode = attributes[.systemFileNumber] as? Int
        }
    }

    /// 本の中の画像 `name` を表紙にする。表紙を作ってから DB の名前を書くので、作れなければ何も変わらない。
    /// ファイルを書けなかったときも、名前を元に戻してから投げる。
    /// 名前は書き込みの前に変える（外部の表紙の本は、名前が `@external` のままだと `writeCover` が書かない）。
    /// 作っている間に別のクライアントが外部の表紙を入れたか入れ直していたら、そちらを残して何もしない。
    @discardableResult
    static func chooseCoverImage(
        _ name: String, for row: BookRow, bundleURL: URL, db: Database,
        userExtensions: UserExtensionMap = UserExtensionStore.shared.snapshot,
        servedBundles: [URL] = [],
        simulateRaceBeforeSave: (@Sendable () async -> Void)? = nil
    ) async throws -> CoverRegenOutcome {
        let url = coverURL(bundleURL: bundleURL, bookID: row.id)
        let before = CoverFileStamp(url)
        let cover = try await makeCover(
            sourceURLPath: row.path, preferredName: name, bundleURL: bundleURL,
            userExtensions: userExtensions, servedBundles: servedBundles,
            unreadableMessage: L10n.text("この画像は読み取れないため、表紙に使えません。今の表紙はそのままです。"))
        await simulateRaceBeforeSave?()   // テスト専用（本番は常に nil）
        // No await from here to the write (or to the rollback).
        let previousName = (try db.fetchBook(id: row.id) ?? row).coverImageName
        if CoverSource.isExternal(previousName), let now = CoverFileStamp(url),
           !CoverSource.isExternal(row.coverImageName) || now != before {
            return .skippedExternal
        }
        try db.updateBook(id: row.id, patch: BookPatch(coverImageName: name))
        do {
            return try writeCover(cover, bookID: row.id, bundleURL: bundleURL, db: db)
        } catch {
            let restore = previousName.map { BookPatch(coverImageName: $0) } ?? BookPatch(clearCoverImageName: true)
            do {
                try db.updateBook(id: row.id, patch: restore)
            } catch let restoreError {
                logger.error("cover: could not restore the name, bookID=\(row.id, privacy: .public) error=\(diagnosticSummary(of: restoreError), privacy: .public)")
            }
            throw error
        }
    }

    /// 表紙を取り出して縮める（何も書かない）。パスが無い・作れない形式・画像が無い・読めないなら 400、
    /// 開く前の確かめで断られたら 404。`unreadableMessage` は、取り出せた画像が読めないときの文
    /// （nil なら、表紙の画像が無いときと同じ文）。
    private static func makeCover(
        sourceURLPath: String?, preferredName: String?, bundleURL: URL,
        userExtensions: UserExtensionMap, servedBundles: [URL], unreadableMessage: String? = nil
    ) async throws -> Data {
        guard let path = sourceURLPath else {
            throw HTTPError(.badRequest, message: L10n.text("本の実ファイルが見つかりません"))
        }
        guard let sourceURL = BookFileGuard.openableURL(forPath: path, servedBundles: servedBundles + [bundleURL]) else {
            throw HTTPError(.notFound)
        }
        do {
            let data = try await CoverRefresher.extractCoverData(sourceURL: sourceURL, preferredName: preferredName,
                                                                 userExtensions: userExtensions)
            guard let resized = await CoverRefresher.resizeCoverDataOffMain(data, maxPixelSize: 1200) else {
                if let unreadableMessage { throw HTTPError(.badRequest, message: unreadableMessage) }
                throw CoverRefreshError.noCoverImage
            }
            return resized
        } catch CoverRefreshError.unsupportedFormat {
            let ext = (path as NSString).pathExtension
            throw HTTPError(.badRequest, message: L10n.format("この形式（.%@）は表紙を自動生成できません", ext.isEmpty ? "?" : ext))
        } catch CoverRefreshError.noCoverImage {
            throw HTTPError(.badRequest, message: L10n.text("この本には表紙画像がありません"))
        }
    }

    /// 直前の行を確かめて表紙を書く。確かめと書き込みの間に待ちを入れないよう、同期の関数にしている。
    private static func writeCover(_ resized: Data, bookID: Int, bundleURL: URL, db: Database) throws -> CoverRegenOutcome {
        let url = coverURL(bundleURL: bundleURL, bookID: bookID)
        // Important #1 の再確認（この行の直後に await は無い＝書き込みまでアトミック）。
        if let fresh = try? db.fetchBook(id: bookID), CoverSource.isExternal(fresh.coverImageName),
           FileManager.default.fileExists(atPath: url.path) {
            return .skippedExternal   // 外部表紙へ切り替わっていて、かつその表紙ファイルが現存する: no-op（既存 200/204 を維持）
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try resized.write(to: url, options: .atomic)   // 途中で失敗しても、前の表紙が残る
        return .wroteAuto
    }

    /// G12b-2c: GET/PUT 応答用に現在の監視設定を DTO 化する（folders に subfolderMode 反映＋presets 同梱）。
    /// `revealPaths` が false のときは path を表示名（最後の要素）に、baseline を空にする（admin 以外への GET）。
    /// `pathOperationsAllowed` は GET の応答にだけ載せる（PUT の応答は nil）。
    static func buildWatchConfigDTO(lib: ServedLibrary, revealPaths: Bool,
                                    pathOperationsAllowed: Bool? = nil) throws -> WatchConfigDTO {
        let enabled = ((try? lib.db.getLibrarySetting(key: "folder_watch_enabled")) ?? nil)
            .map { $0 == "1" || $0 == "true" } ?? false
        let foldersJSON = (try? lib.db.getLibrarySetting(key: "watched_folders")) ?? nil
        let folders: [WatchedFolder] = foldersJSON.flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode([WatchedFolder].self, from: $0) } ?? []
        let presetsJSON = (try? lib.db.getLibrarySetting(key: "filename_format_presets")) ?? nil
        let presets: [FilenameFormatPreset] = presetsJSON.flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode([FilenameFormatPreset].self, from: $0) } ?? []
        let folderDTOs = folders.map { f in
            WatchedFolderDTO(id: f.id,
                             path: revealPaths ? f.path : (f.path as NSString).lastPathComponent,
                             enabled: f.enabled, presetID: f.presetID,
                             baseline: revealPaths ? f.baseline : [],
                             subfolderMode: WatchedFolderDTO.SubfolderMode(rawValue: f.subfolderMode.rawValue) ?? .topLevelOnly)
        }
        // G55: 名前は保存値のまま送る（訳さない）。Accept-Language で JSON が変わらないように。
        let presetDTOs = presets.map { FilenameFormatPresetDTO(id: $0.id, name: $0.storedOrFormatName) }
        return WatchConfigDTO(enabled: enabled, folders: folderDTOs, presets: presetDTOs,
                              pathOperationsAllowed: pathOperationsAllowed)
    }
}

/// 開く前の確かめで断った行（`BookFileGuard.Refused`）を 404 にする。原本が無いなどのほかのエラーはそのまま。
private func notFoundWhenRefused<T: Sendable>(_ body: () async throws -> T) async throws -> T {
    do {
        return try await body()
    } catch is BookFileGuard.Refused {
        throw HTTPError(.notFound)
    }
}

/// unlock リクエストボディ。
struct UnlockRequestBody: Decodable {
    let password: String
}

/// progress 書き込みリクエストボディ（ファイルスコープ — swiftc ASTMangler 対策）。
struct ProgressRequestBody: Decodable {
    let page: Int
    /// G26 Codex Important #1: ユーザーが明示的に「最初から」を選んだことを表す任意フィールド。
    /// 省略（旧クライアント）＝ nil ＝ false。true のとき打ち切り読みの保護下限を 0 に落とす。
    let restart: Bool?
}

/// 方向書き込みボディ（swiftc ASTMangler 対策でファイルスコープ）。
struct DirectionRequestBody: Decodable {
    let direction: String?
}

/// 4.2c-9: レート更新リクエストボディ（ファイルスコープ）。role 不問（R でも可・共有評価）。
struct RatingRequestBody: Decodable {
    let rating: Int
}

/// 4.2c-9: 未読(unseen)更新リクエストボディ（ファイルスコープ）。role 不問（R でも可・共有閲覧状態）。
struct UnseenRequestBody: Decodable {
    let unseen: Bool
}

/// ?filter=<URL-encoded JSON FilterState> をデコードする。
/// - パラメータ無し / 空文字列 → 空 `FilterState`（フィルタ指定なし）
/// - JSON として壊れている → **`HTTPError(.badRequest)`**
///
/// G26 以前は両者を空 `FilterState` に潰していたため、**壊れた（あるいは部分的な）JSON を
/// 送ると絞り込みが黙って無視され、絞られていない一覧が返っていた**。部分 JSON は
/// `FilterState.init(from:)` が既定値で受けるようになったので、ここに来る失敗は
/// 「JSON として妥当でない」場合だけになる。
/// 1 列の値が上限を超えたら 400 `too_many_values`。
private func decodeFilterState(from jsonString: String?, limits: RequestLimits) throws -> FilterState {
    guard let s = jsonString, !s.isEmpty else { return FilterState() }
    guard let data = s.data(using: .utf8),
          let fs = try? JSONDecoder().decode(FilterState.self, from: data)
    else { throw HTTPError(.badRequest) }
    let valueCounts = [fs.bookTypes.count, fs.genres.count, fs.serieses.count, fs.authors.count, fs.netas.count,
                       fs.keywordAs.count, fs.keywordBs.count, fs.keywordCs.count]
    if valueCounts.contains(where: { $0 > limits.filterValuesPerColumn }) { throw limitError(.tooManyValues) }
    return fs
}

/// ?browse=<URL-decoded JSON [{"column":…,"value":…}]> から [(String,String)] をデコードする。
/// クライアントは [BrowseConstraint] (オブジェクト配列) として送信する。
/// - 入力が nil / 空文字列 / JSON として不正（デコード失敗）の場合: 空配列にフォールバックする
///   （呼び出し側で 400 にしない）。
/// - 入力が JSON として妥当だが、含まれる列名が許可リスト外の場合: `HTTPError(.badRequest)` を
///   投げる（SQL injection 防御・4.2b-1b-2b）。この 2 条件は排他的な入力ケースであり、
///   同じ入力に対して両方が同時に成り立つことはない。
/// - 要素の数が上限を超えた場合: 400 `too_many_values`。
private func decodeBrowseConstraintsValidated(from jsonString: String?,
                                              limits: RequestLimits) throws -> [(String, String)] {
    guard let s = jsonString, !s.isEmpty,
          let data = s.data(using: .utf8),
          let arr = try? JSONDecoder().decode([BrowseConstraint].self, from: data)
    else { return [] }
    if arr.count > limits.browseConstraints { throw limitError(.tooManyValues) }
    let pairs = arr.map { ($0.column, $0.value) }
    for (column, _) in pairs {
        guard allowedFacetColumns.contains(column) else { throw HTTPError(.badRequest) }
    }
    return pairs
}

/// ?scope=<scope>&scopeId=<Int64>&recentDays=<Int> から SidebarScope をデコードする。
/// 不正値・未知の scope は .library にフォールバックする（呼び出し側で 400 にしない）。
private func decodeSidebarScope(scope: String?, scopeId: Int64?, recentDays: Int?) -> SidebarScope {
    switch scope {
    case "favorites":
        return scopeId.map { SidebarScope.favorites(playlistID: $0) } ?? .library
    case "recent":
        return .recent(days: recentDays ?? 7)
    case "shelf":
        return scopeId.map { SidebarScope.shelf(playlistID: $0) } ?? .library
    case "smartShelf":
        return scopeId.map { SidebarScope.smartShelf(playlistID: $0) } ?? .library
    default:
        return .library
    }
}

// MARK: - ファイルの場所を指定する操作の旗・受け入れない場所（403）

extension LibraryServerCore {
    /// この口でファイルの場所を指定する操作が許されていないときの 403（code `path_operations_disabled`）。
    /// 文はハンドラの中（`LanguageMiddleware` の言語の内側）で呼んで組む。
    static func pathOperationsDisabled() -> CodedErrorResponse {
        CodedErrorResponse(
            status: .forbidden, code: "path_operations_disabled",
            message: L10n.text("共有サーバの設定で、ファイルの場所を指定する操作が許可されていません"))
    }

    /// 再リンクの差し替え先を受け入れないときの 403（code `path_not_acceptable`）。文はハンドラの中で組む。
    static func pathNotAcceptable() -> CodedErrorResponse {
        CodedErrorResponse(
            status: .forbidden, code: "path_not_acceptable",
            message: L10n.text("この場所のファイルには再リンクできません"))
    }

    /// ゴミ箱へ送る対象を受け入れないときの 403（code `trash_not_acceptable`）。文はハンドラの中で組む。
    static func trashNotAcceptable() -> CodedErrorResponse {
        CodedErrorResponse(
            status: .forbidden, code: "trash_not_acceptable",
            message: L10n.text("この本のファイルはゴミ箱へ送れません"))
    }

    /// 監視フォルダの設定を読む。設定が無ければ空。読めない・解釈できないときは投げる
    /// （ファイルを動かす前の確かめで使う。空とみなして確かめを素通りしないため）。
    static func readWatchedFolders(lib: ServedLibrary) throws -> [WatchedFolder] {
        guard let json = try lib.db.getLibrarySetting(key: "watched_folders") else { return [] }
        return try JSONDecoder().decode([WatchedFolder].self, from: Data(json.utf8))
    }

    /// その場所に何か（リンクそのものを含む）があれば true。リンクはたどらない。
    static func entryExists(atPath path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }

    static func storedWatchedFolders(lib: ServedLibrary) -> [WatchedFolder] {
        let json = (try? lib.db.getLibrarySetting(key: "watched_folders")) ?? nil
        return json.flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode([WatchedFolder].self, from: $0) } ?? []
    }
}

extension LibraryServerCore {
    /// 取り込みの失敗 1 件を応答の形にする。`BookImportError` の 3 種はそれぞれの code、
    /// それ以外は `other`（文は定型文。元の Error の文はパス以外の情報を含みうるので載せない）。
    /// 文は `L10nLang.current`（リクエストの Accept-Language）で作る。
    static func addBookFailure(path: String, error: any Error) -> AddBookFailureDTO {
        let code: String
        switch error as? BookImportError {
        case .fileNotFound?: code = "file_not_found"
        case .folderHasNoImportablePages?: code = "folder_has_no_importable_pages"
        case .isPackage?: code = "is_package"
        case nil: code = "other"
        }
        return AddBookFailureDTO(path: path, code: code, message: L10n.addBookFailureMessage(code: code))
    }
}
