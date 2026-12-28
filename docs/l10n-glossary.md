# StackNest 用語集（日本語 → 英語）

この表が訳語の正本。新しい語を訳したらここに追記する（spec §6 は起点の写し）。
文体: メニューとボタンは Apple HIG の Title Case、説明文とエラーは文頭だけ大文字の文、省略記号は `…`（U+2026）。

段 1（8 単位の並列翻訳）の追記節は、段 2（Task S2-B・2026-09-27）で分野ごとの表にまとめ直した。
割れていた訳は 1 つに決め、決めた訳だけを残している（経緯は `.superpowers/sdd/2026-09-27-phase-g55-localization/task-S2B-report.md`）。
App の文字列カタログは **1 つの日本語キーに 1 つの英訳**しか持てない。同じ日本語を別の意味で使っている箇所は、S2-C で英語のドット区切りキーに分けた（§5）。

## 1. 基本語（起点の表）

| 日本語 | 英訳 | 備考 |
|---|---|---|
| ライブラリ／庫 | Library | 「庫」は略称。英語では区別しない |
| シェルフ／棚 | Shelf | サイドバーのセクション見出しは複数形 Shelves |
| スマートシェルフ | Smart Shelf | サイドバーのセクション見出しは複数形 Smart Shelves（キー `sidebar.section.smartShelves`・§5） |
| 本・書籍 | Book | 画像セット・動画も含めて Book |
| 巻 | Volume（略記 Vol.） | 巻送りは Next Volume／Previous Volume |
| シリーズ | Series | |
| 内蔵ビューア／外部ビューア | Built-in Viewer／External Viewer | `Built-In` とは書かない |
| 表紙 | Cover | |
| 見開き | Two-Page Spread（短縮時 Spread） | ビューアの HUD・トグルは Spread |
| ページ送り | Page Turn | 設定名・演出名。キー操作の動作名は Next Page（§4） |
| 巻末 | End of Volume | Web の巻末ダイアログの見出しも End of Volume |
| 続きから読む | Resume Reading | 再開ダイアログは Resume／Start Over（§2.2） |
| ルーペ | Magnifier | 倍率は Magnifier Zoom |
| スタンプ | Stamp | |
| ブラウザ（属性列） | Browser | Web ブラウザと紛れる箇所は Column Browser |
| レート／評価 | Rating | 「評価」は同義の別表記 |
| 未読／既読 | Unread／Read | |
| ロック／解錠 | Lock／Unlock | ロック設定そのものを外す操作は Remove Lock（§2.4） |
| 共有 | Sharing | |
| グラント | Access Grant | CLI の `grant` グループでは短く grant（List grants 等）。コマンド名に合わせた略 |
| トークン／編集トークン | Token／Edit Token | |
| リモート | Remote | |
| オフライン | Offline Copy／Available Offline | |
| 監視フォルダ | Watched Folder | |
| 取り込み | Import | |
| パッケージ | Package | macOS のパッケージのディレクトリ（`.app` など）。`add` の失敗の理由 `is_package`（G74）。例 “Packages (such as .app) can't be imported as books.” |
| 破損チェック | Integrity Check | CLI の `integrity` と揃う。メニューは Integrity Check… |
| リンク切れ／再リンク | Missing File／Relink | |
| お知らせ | Notice | |
| 厚い本／薄い本／本の一部／画像セット／テキスト／ムービー | Thick Book／Thin Book／Part of Book／Image Set／Text／Movie | 表示だけの訳。`@type` のファイル名トークン（`canonicalLabel(for:)`）は日本語のまま |
| ネタ | Content Notes | 書籍メタデータの自由記述欄（memo とは別枠）。CLI/MCP の `--neta`/`neta` は識別子のまま |
| ゴミ箱 | Trash | macOS 標準訳語 |

## 2. 分野別の語彙

### 2.1 本のフィールド・一覧・フィルタ

| 日本語 | 英訳 | 備考 |
|---|---|---|
| タイトル／作者・著者／ジャンル | Title／Author／Genre | 「作者」「著者」はどちらも Author |
| 登録日・追加日 | Date Added | |
| 読んだ日 | Date Read | 列ヘッダ・スタンプ |
| 最終閲覧日・最終読書日 | Last Read Date | 「最終読書」（Web の詳細行）は Last Read |
| 最後に読んだ日 | Last Read | 既存カタログの訳 |
| 種類 | Type | |
| 関連 | Related | `neta` 列の既定の表示名。§1 の「ネタ」（Content Notes）とは別の日本語 |
| メモ | Memo | |
| キーワード A／B／C | Keyword A／B／C | |
| 巻数 | Volume | |
| ページ数 | Page Count（App のスマートシェルフ条件）／Pages（Web のソート・詳細） | §4 |
| 進行 | Progress | Web の詳細シート |
| メタデータ | Metadata | |
| フィルタ | Filter | 単数形 |
| 既読状態 | Read Status | |
| 消去 | Clear | |
| 検索／並び替え | Search／Sort By（App のメニュー）・Sort（Web） | §4 |
| 正規表現 | regular expression | G76 の検索（`/…/`）。文の中では小文字。「正規表現が正しくありません」は The regular expression is invalid. |
| パターン | pattern | 正規表現の `/` と `/` の間。「パターンが空です」は The pattern is empty. |
| 列名（正規表現の検索の） | field／field name | G76。`列名:/パターン/` は `field:/pattern/`。「検索できない列名です」は Unknown field name. 列名そのもの（`title`・`keywordA` など）は識別子で訳さない |
| フルパス | full path | G76。`path:` の説明。ヘルプの列名の行は Full path |
| グリッド／リスト／カラム | Grid／List／Column | |
| 表示 | View | 設定のタブ名・ツールバーの表示切替 Picker（ヘルプの Settings ▸ View と一致） |
| 表示モード | View Mode | App・Web 共通 |
| リスト/アイコン表示 | List/Icon View | 既存カタログの訳（メニュー） |
| 最近の項目 | Recent Items | 既存カタログの訳 |
| 未読チェック | Toggle Unread | メニュー項目はすべてトグル。キー `menu.toggleUnread`（§5）。日本語キー「未読チェック」の既存訳 Mark as Unread はもう使われない |
| 書籍が選択されていません | No Book Selected（詳細ペインの空状態）／No books selected.（リモートの一括ダウンロードの要約文。キー `remote.batch.noBooksSelected`） | §5 |
| お気に入り | Favorites | DB 保存名 `お気に入り` は変えない（kind で判定・表示だけ訳す） |
| ラベル | Label（グラントのラベル欄）／Labels（ライブラリ設定のタブ名。キー `settings.tab.labels`） | §5 |
| (無題) | (Untitled) | |
| すべて | All | ファセット列の先頭項目 |
| 詳細ペイン | Detail Pane | 表紙の表示切替は Detail Pane Cover／ツールチップ Show or hide the cover in the detail pane |
| 上ペイン／ファセット／伏せ字 | Top Pane／Facets／Hidden | |
| ・（箇条書きの行頭記号） | • (U+2022) または `, `（列挙の区切り） | 列挙に使うと主語が複数になりうるので、動詞の数に依存しない語順にする（例 Spotlight indexing is turned off for “%@”） |

スマートシェルフの演算子（Picker 項目・Title Case）:

| 日本語 | 英訳 |
|---|---|
| が次と等しい／を含む／で始まる／で終わる | Equals／Contains／Starts With／Ends With |
| 以上／以下 | At Least／At Most |
| 以内／より前（日付） | Within／Older Than |
| である／ではない | Is／Is Not |

日付フィルタ（`DateFilterRow`）の方向 Picker も同じ訳（以内 → Within、以前 → Older Than）。英語では Picker が数値の前に来る（Within [7] days）。

### 2.2 ビューア・電子書籍

| 日本語 | 英訳 | 備考 |
|---|---|---|
| 単ページ | Single Page | Spread の対 |
| 表紙独立／先頭からペア | Cover on Its Own Page／Paired from First Page | |
| ページ方向 | Page Direction | Right to Left／Left to Right |
| 読み方向（Web） | Reading Direction | 選択肢は Left to Right／Right to Left (Manga) |
| 続きから／最初から | Resume／Start Over | App の再開ダイアログ・Web の巻送りダイアログ共通。問いは Resume reading? |
| キー操作・キー割り当て | Key Bindings | |
| ページ送りの演出 | Page Turn Effect | |
| ノンブル | Page Number | 設定の名前は「章ごとのページ番号を表示」＝ Show Page Numbers per Chapter（G57。「ノンブル」は画面に出さない） |
| 全画面で開く | Open Full Screen | 画像ビューア・電子書籍ビューアの節に同じ名前で置く（G57。カタログは以前から Open Full Screen だったので表に合わせた） |
| 次の巻へ／先頭へ／本を閉じる | Next Volume／To the Beginning／Close the Book | Web の巻末ダイアログ |
| ルーペの形・大きさ | Circle／Square、Small／Medium／Large | |
| キー操作のセクション | Navigation／Zoom／Spread & Slideshow／Volume Navigation／Other | |
| アーカイブ／画像／フォルダ／動画／テキスト | Archive／Image／Folder／Video／Text | `BookCategory`（ビューア選択の分類。本の種類ラベルとは別語彙） |
| 拡張子 | Extension | G64。設定の行の名前は File Extensions（キー `settings.extensions.row`）、一覧の列の見出しは Extension（キー `settings.extensions.column.extension`）、文中は file extension |
| 種類（拡張子の振り分け先） | Category | G64。`BookCategory` のこと（キー `settings.extensions.category`）。「種類ごとの外部ビューア」の per-category と同じ語で、本の種類（Type）とは別 |
| 標準（の拡張子） | Standard | G64。StackNest が最初から知っている拡張子（29 個） |
| 拡張子と種類 | File Extensions and Categories | G64。設定 ▸ 表示 ▸ 外部ビューアの「拡張子」から開くシートの題 |
| Quick Look の縮小画像 | Quick Look thumbnail | G64。足した拡張子の本の表紙の最後の手段 |
| 電子書籍 | E-Book | 見出しは E-Book、文中は e-book。EPUB 用外部ビューア未設定時の表示名。複数形 E-Books (EPUB)。「EPUB」は形式そのものを指すときだけ使う（G57）。画面・エラー・ヘルプの「EPUB」は G57 Task 6 でこの規則に統一した（ファイルの中のメタデータ・ライセンスの技術名・形式の併記・外部ビューアの形式別指定は残した） |
| ビューア共通／画像ビューア／電子書籍ビューア | All Viewers／Image Viewer／E-Book Viewer | 設定 ▸ 内蔵ビューアの節の見出し（G57） |
| 和文（の書体） | Japanese (Typeface) | 和文の書体 = Japanese Typeface（G57） |
| 欧文（の書体） | Latin (Typeface) | 欧文の書体 = Latin Typeface（G57）。Western・Roman は使わない |
| 書体 | Typeface | EPUB の書体設定（G56-S3）。フォント本体の名前（`displayName`）は訳さない |
| 生成り | Cream | EPUB のライト背景の選択肢（G56-S3） |
| カスタム（背景） | Custom | 背景の選択肢。色は 背景色 = Background Color・文字色 = Text Color（G57） |
| 配色 | Color Theme | システムに合わせる／ライト／ダーク（G54-S2b。G57 で「EPUB の」を外した） |
| 横方向のスクロールでページを送る／横スクロールでの送りの向きを反対にする | Turn Pages with Horizontal Scrolling／Reverse Horizontal Scroll Direction | G57・G59 で改名 |
| スクロールでページを送る | Turn Pages by Scrolling | G59 |
| 読みやすさを優先 | Prefer Readability | 「本の配色より読みやすさを優先」＝ Prefer Readability over Book Colors（G56-S3） |

### 2.3 ファイル操作・取り込み・監視

| 日本語 | 英訳 | 備考 |
|---|---|---|
| ファイル名を変更…／ファイルを移動…／ファイルをゴミ箱に移動… | Rename Files…／Move Files…／Move to Trash… | 選択中の本（複数可）に効くメニュー。ヘルプのキー表も同じ |
| ライブラリから削除 | Remove from Library | Undo 名も Remove %lld Item(s) from Library |
| ファイルを再指定… | Relink File… | |
| リンク切れを検出…／リンク切れの検出と再リンク | Find Missing Files…／Find Missing Files and Relink | 「検出」は Find（Detect は使わない）。開始ボタンは Start、再実行は Find Again |
| 重複を検出… | Find Duplicates… | |
| 命名プリセット／プリセット | Naming Preset／Preset | 既定のプリセット名 `既定` は保存値のまま、表示は Default |
| （プリセットの）のコピー | copy（小文字・Finder と同じ） | 例 “Default copy” |
| 自動追加 | Auto-Add | |
| 自動分類 | Auto-Classify | 本の種類の自動判定。U4 の Auto-Categorization から統一（§3） |
| 既定に従う（現在: …） | Follow the Default (Currently: …) | |
| 有効／無効 | On／Off | このライブラリで有効 → On for This Library |
| サブフォルダ | Subfolder | 選択肢 Don't Import Subfolders／Import Each Subfolder as One Book／Import Subfolder Contents Individually |
| 既存も取り込む | Import Existing Files | |
| 取り込み直し（監視フォルダの取り込み済みの記録を消して取り込み直す） | Re-import | CLI `watch import-existing`・MCP `stacknest_watch_import_existing`（G72）。例 “Requested a re-import of the watched folder” |
| 監視フォルダを今すぐスキャン | Scan the Watched Folders Now | CLI `watch scan-now`・MCP（G72）。文中は小文字 “scan the watched folders now”。完了の文は “Requested a scan of the watched folders” |
| 厚い本判定閾値 | Thick Book Threshold | ハイフンを付けない |
| Finder タグ | Finder Tag(s) | |
| 同期／再照合 | Sync／Re-sync | 今すぐ再照合 → Re-sync Now、メニュー Re-sync Finder Tags。CLI・MCP・ヘルプも Re-sync（Reconcile は使わない） |

### 2.4 共有・リモート・ロック

| 日本語 | 英訳 | 備考 |
|---|---|---|
| 管理者／編集可／閲覧のみ | Admin／Can Edit／View Only | 接続 tier の表示とグラントの Picker。macOS の「ユーザとグループ」の Admin に合わせる（§3） |
| 共有トークン | Sharing Token | |
| トークンを表示／トークンを隠す／トークンは非表示 | Show Token／Hide Token／Token hidden | アクセシビリティのラベルだけ。画面のボタンは「表示」「隠す」（§5） |
| 全ライブラリ／%lld 庫 | All Libraries／%lld Library(ies) | グラントのスコープ表示 |
| (既定) 閲覧／(既定) 編集 | (Default) View／(Default) Edit | 保存値は日本語のまま。表示だけ `GrantStore.displayLabel(for:)` で訳す |
| 接続 | Connect（ボタン）／Connection（共有設定のセクション見出し。キー `sharing.section.connection`） | §5 |
| 変更（サーバ名の変更シートのボタン） | Rename | キー `remote.server.rename`（§5）。ロック設定の「変更」ボタンは Change のまま |
| ペアリング | Pairing | |
| この端末のペアリングを解除／解除する（Web） | Unpair This Device／Unpair | 確かめのボタンは Unpair、やめるは Cancel |
| この端末のペアリングを切り替えますか？／切り替える／もう一度（Web） | Switch this device to a different pairing?／Switch／Try Again | 新しい鍵を確かめる画面 |
| 読むだけ／編集／管理（Web の tier の表示名） | View Only／Can Edit／Admin | App の「閲覧のみ／編集可／管理者」と同じ訳 |
| 配信インジケータ | Broadcast Indicator | |
| ロック解除（パスワードロックを外す操作） | Remove Lock | 生体認証・Apple Watch によるセッションの「解錠」（Unlock）とは別物 |
| パスワードロックを設定する（トグル） | Lock This Library with a Password | |
| パスワードの試行が多すぎます | Too many password attempts | 解錠・ロックの変更・解除の 429。「試行」は attempt。続けて「少し待ってからやり直して」は “Wait a moment and try again.” |
| 表示件数 / スクロール（Web） | Items Per Page / Scroll | 選択肢は {n} per page／Infinite Scroll |
| 1ページ [n] 件（App のリモート一覧） | Show [n] per page | 2 つの素のキー「1ページ」「件」の訳 |
| StackNest と読書位置を同期する（対応アプリのみ） | Sync Reading Position with StackNest (Supported Apps Only) | G60。設定 ▸ 表示 ▸ 外部ビューアのトグル。文中で短く呼ぶときは Sync Reading Position with StackNest |
| 本専用のトークン | per-book token | G60。外部ビューアに渡す、1 冊だけを読めるトークン。文中は小文字 |
| 参照ファイル | reference file | G60。`.stacknestbook`。文中は小文字 |
| 共有サーバ | shared server | 文中は小文字。説明文では、共有サーバの利用者は「共有トークン」（sharing token）・tier は「管理者」（Admin）で書く（「鍵」「書庫」は使わない）。設定のスイッチ「共有サーバから、ファイルの場所を指定する操作を許可する」→ “Allow operations that specify file locations from the shared server” |
| ファイルの場所を指定する操作 | operations that specify file locations | 本の追加・再リンク・監視フォルダの追加と変更。サーバの 403（`path_operations_disabled`）の文では “File location operations” |
| ローカルコントロールの受け口（127.0.0.1） | Local Control endpoint (127.0.0.1) | G60。エラーの理由の中では小文字始まり（the Local Control endpoint …） |
| この Mac の中だけの受け口 | 127.0.0.1 (this Mac only) | G60。設定とヘルプの説明文 |
| 接続先（CLI の --url・STACKNEST_URL） | server | G81。CLI の誤りの文（When you specify the server (--url or STACKNEST_URL) …）。既存の「接続先を解決できませんでした」は server endpoint |
| 中断しました。削除済み／失敗／結果不明／未処理（CLI の rm） | Stopped. Removed / Failed / Unknown / Not processed | G87。途中で止めたときの要約の行。空の所の「なし」は none |
| コマンド行で渡す | pass on the command line | G81。CLI の警告（Passing --token on the command line …） |
| この接続は暗号化されません。Tailscale のアドレスを選んでください。 | This connection isn't encrypted. Choose a Tailscale address. | G82。共有トークンの QR の画面で、選んだ接続先が Tailscale でも loopback でもないときの注意。接続の一覧の印の説明（ツールチップ）にも使う |
| 印の付いた接続は暗号化されません。Tailscale のアドレスを使ってください。 | Connections marked with a warning aren't encrypted. Use a Tailscale address. | G82。共有の設定 ▸ 接続の一覧の下の注記 |
| Tailscale からの接続だけ受ける | Accept Only Tailscale Connections | G82。共有の設定のスイッチ。文中で説明するときは accept only connections through Tailscale |
| この Mac の中からの接続 | connections from this Mac | G82。loopback（127.0.0.1・::1）の接続。「Tailscale からの接続だけ受ける」の説明とヘルプ |
| ライブ同期のイベントの流れ | live sync event stream | G82。`/events` の応答。「Tailscale からの接続だけ受ける」のヘルプで、オンにした時点で続いている応答の例 |
| 代理（`tailscale serve`・funnel など） | proxy | G82。共有サーバへ取り次ぐもの（同じ Mac で動かすものを含む）。ヘルプでは「代理（リバースプロキシ）」・reverse proxy とも書く |
| この Mac の名前 | this Mac's names | G82。共有サーバが受ける名前（ホスト名・○○.local・Tailscale の MagicDNS の名前）。ヘルプの共有の段落 |
| ホスト名・○○.local・Tailscale の MagicDNS の名前 | its host name, its .local name, or its Tailscale MagicDNS name | G82。「この Mac の名前」の中身。MagicDNS は訳さない |
| 別の名前を付けて開く | open it under another name | G82。代理などで、この Mac の名前でも IP アドレスでもない名前で共有サーバを開くこと（断る） |
| ローカルネットワークの許可 | Local Network permission | G82。macOS のプライバシーの許可。MagicDNS の名前（…ts.net）で共有サーバを開くのに要る。場所は macOS の表記のまま書く（ヘルプでは ▸ を使わず「システム設定の「プライバシーとセキュリティ」の「ローカルネットワーク」」→ in System Settings, go to Privacy & Security, then Local Network。▸ の名前は App のカタログと照合されるため） |
| ブラウザに表示されるアドレスと共有サーバが受け取るアドレスが違うとき | when the address shown in the browser differs from the one the shared server receives | G82。ヘルプの共有の段落。代理が名前を書き換える・HTTPS を受け持つなどで、Web ブラウザからの書き込みを断るとき |
| Tailscale のインターフェースを通らない接続 | connections that don't go through the Tailscale interface | G82。「Tailscale からの接続だけ受ける」のヘルプ。相手へ返す経路が、受けた側の Tailscale のアドレスを持つインターフェースを通らない接続（断る） |
| 対応アプリ | supported app | G60 v3。Info.plist の `StackNestViewerSupport` で対応を宣言したアプリ。文中は小文字 |
| 〈アプリ名〉 が本を読み込んでいません | 〈app〉 hasn't loaded the book. | G60 v3。参照ファイルを渡してから一定時間後のお知らせ |
| 従来の開き方で開く | Open the Usual Way | G60 v3。そのお知らせのボタン（ローカル＝ファイルのまま、リモート＝内蔵ビューア） |
| 〈アプリ名〉：未対応（今までどおり開きます） | 〈app〉: Not supported (opens the usual way) | G60 v3。設定 ▸ 表示 ▸ 外部ビューアの状態の行 |
| 〈アプリ名〉：対応を宣言（未確認） | 〈app〉: Declares support (not yet confirmed) | G60 v3。同上 |
| 〈アプリ名〉：対応を確認（〈日時〉・〈版〉） | 〈app〉: Support confirmed (〈date〉, version 〈version〉) | G60 v3。同上。版が分からなければ日時だけ |
| 開き直す・開き直し（外部ビューアから） | reopen | 前に渡した本を、ビューアの側からもう一度開くこと。設定「外部ビューアからの開き直しを許可する」は Allow External Viewers to Reopen Books |
| 券（開き直しの） | ticket | 開き直しのために、本と一緒に外部ビューアへ渡すもの。部品（StackNestViewerKit）の `reopenTicket` と同じ語。トークン（token）とは別物なので訳し分ける。文中は小文字 |
| 券を無効にする | invalidate | 画面では「前に渡した本を開き直せないようにする…」= Stop Reopening Earlier Books…、確認のボタンは Invalidate |
| （本を）渡す | hand over | StackNest が外部ビューアに本を開かせること |
| 名乗り（X-StackNest-Viewer） | identification header | G60 v3。形式の文書だけで使う |
| 中継（する） | relay | G60 v3（spec §5.8・試用）。リモートの本を 127.0.0.1 の口で取り次ぐこと。文中は小文字 |
| サーバが混み合っています | The server is busy | 混雑で断るときの文。続く「少し待ってからやり直してください」は Wait a moment and try again. |
| サーバに断られました | The server refused the request | 施錠でも鍵の誤りでもない 403 のときの Web の文（トースト・ペアリングの画面）。句点なし |
| 絞り込みの値 | filter value | 上限を超えたときのエラーの文。文中は小文字（Too many filter values.） |
| （上限 %lld） | (limit: %lld) | 数の上限を超えたときのエラーの文の末尾。長さは（上限 %lld 字）→ (limit: %lld characters) |
| スキャンがすでに進んでいます | A scan … is already running | 同じライブラリのスキャンが重なったときのエラーの文 |
| 画素数 | pixels | 大きすぎる画像を断る文では has too many pixels |

### 2.5 破損チェック・メンテナンス・バックアップ

| 日本語 | 英訳 | 備考 |
|---|---|---|
| ファイルの破損チェック(…) | Integrity Check(…) | メニュー・ウィンドウ題 |
| 簡易チェック／詳細（CRC）チェック | Quick Check／Detailed (CRC) Check | |
| 未検査をスキャン／全件やり直し／前回破損のみ再検査 | Scan Unchecked／Recheck All／Recheck Damaged Only | ヘルプも同じ語 |
| 破損／劣化 | Damaged／Degraded | 「劣化」は前回 OK → 今回破損 |
| 対象外 | Not applicable | 破損チェックの対象にしない本。CLI・JSON・MCP では状態の値 `unsupported` のまま |
| バックアップ | Backup | |
| メンテナンス | Maintenance | |
| データベースを検査 | Check Database | |
| 表紙を再生成 | Regenerate Cover（詳細ペインの右クリック・1 冊）／Regenerate Covers（ライブラリ設定のメンテナンス・全体。キー `settings.maintenance.regenerateCovers`） | §5。ヘルプも同じ |
| 中断 | Stop／Stopped | 実行中ジョブの停止（Cancel ではない） |

### 2.6 その他（段 2 までに個別に決めたもの）

| 日本語 | 英訳 | 備考 |
|---|---|---|
| ファイル名では「%@」 | In filenames: “%@” | ラベル編集シートの補足キャプション（英語 UI でのみ出る） |
| libarchive の版不一致メッセージ | The libarchive header (%lld) and the runtime library (%lld) are different versions. | `LibarchiveVersion.mismatchMessage` |
| フル先読み（Tier3）／キャッシュ上限 | Full Prefetch (Tier 3)／Cache Limit | Web のリーダー設定 |
| リーダー設定／本の詳細／ステップ | Reader Settings／Book Details／Steps | Web |
| アップデート | Update（設定の節の見出し・ヘルプの項は複数形 Updates） | G69。自動アップデート（Sparkle）。文中は update |
| アップデートを確認… | Check for Updates… | G69。アプリのメニュー（「StackNest について」の下） |
| アップデートを自動で確認する | Automatically Check for Updates | G69。設定 ▸ 一般 ▸ アップデートのトグル（ほかのトグルに揃えて Title Case） |
| アプリのアップデート | App updates | G69。「StackNest について」の Credits・ヘルプ・README の Sparkle の行（ヘルプのリンクの文は「Sparkle — app updates」）。「アプリの自動更新」は使わない（黙って入れると読めるため） |
| 第三者ライセンス | third-party notices | G69。アプリに同梱する `ThirdPartyNotices.txt`（ライセンスの全文）。ヘルプの「オープンソースと謝辞」から開く |
| 最後に確認した日時／まだ確認していません | Last Checked／Never | G69。同じ節の行。値は日時か Never |

## 3. 文体の規則

- **Title Case**: メニュー項目・ボタン・タブ・設定項目の見出し・Picker の選択肢・ツールバーのラベル・ビューア HUD のうち名詞句や状態のもの（Spread、Magnifier On、Last Page、Loading Next Volume…）。
- **文（文頭だけ大文字）**: 説明文・エラー・確認・ステータス行・**NSAlert の messageText と SwiftUI の `.alert`／`.confirmationDialog` の題**・ビューア HUD のうち動詞を含む節（Can't open the next volume、Moved to the first page）。
- **末尾の句点**: アラートの題とステータス行・短いエラー行には付けない（Couldn't open the library）。複数の文からなる説明・本文の文には付ける。日本語が 。 で終わる短い文は付けてよい（段 1 の訳の多くはこれに従っている）。
- **エラーの言い回し**: できなかったことは `Couldn't …`、恒常的にできないことは `Can't …`。`Failed to …`／`… Failed` は使わない（「%lld 件失敗」のような件数の要約だけは `%lld failed`）。
- **件数**: 「件」は item(s)、「冊」は book(s)。本の削除確認のように対象を明示したい文では book(s) を使ってよい。`(s)` は使わない。単数・複数を 1 つのキーで持てない 2 つの数の文は、名詞を数の前に出して数に依存しない形にする（Missing files: %1$lld (in folders: %2$lld)）。
- **省略記号** `…`（U+2026）。引用には “ ” を使う（UI の項目名の引用も “Move to Trash”）。**アポストロフィはまっすぐな `'`**（don't、library's）。段 1 で ’ を使っていた訳は S2-B で ' に揃えた。
- **CLI**: `--help`／abstract は文頭だけ大文字の名詞句・動詞句（例 "Access token"、"List shelves in the library"）。エラー文・確認文は文。複数形は `L10nEntry(one:other:)`。
- **MCP**（`mcp-stacknest/`）: テーブルを持たず、docstring と例外メッセージを直接英語で書く（言語切り替えなし）。
- **Web**: タッチ操作を前提に tap と書く（Couldn't load. Tap to retry）。

## 4. 文脈で訳し分ける語

| 日本語 | 訳し分け | 理由 |
|---|---|---|
| ページ送り | 設定・演出名は Page Turn、キー操作の動作名（`ViewerActionDisplay`）は Next Page | 動作名は「ページ戻し」→ Previous Page と対になる |
| ページ数 | App のスマートシェルフ条件は Page Count、Web のソート・詳細行は Pages | Web は狭い列に入る短い語 |
| 並び替え | App のメニューは Sort By、Web のボタンは Sort | Web は単独のボタン |
| 設定 | App の外部表紙シートのボタンは Set、Web のリーダーの歯車は Settings | 別の画面・別の辞書で意味が違う |
| 以内／以前 | どちらも Picker の選択肢として Title Case（Within／Older Than） | 段 1 の小文字 within／older than は Picker の他の項目と揃わなかった |

## 5. 文脈で分けたキー（S2-C）

App のカタログは同じ日本語キーに 1 つの訳しか持てない。同じ日本語を意味の違う箇所で使っていたものは、
合わない側の呼び出しだけを **英語のドット区切りキー＋元の日本語の `defaultValue`** に分けた
（`String(localized: "sidebar.section.smartShelves", defaultValue: "スマートシェルフ")`）。
日本語 UI は `defaultValue`（とカタログの `ja`）がそのまま出るので一字一句変わらない。

- 訳は `tools/l10n/fragments/S2C.json` に `{ "key": { "ja": "元の日本語", "en": "English" } }` の形で書く。
  `merge_fragments.py` が `ja` と `en` の両方の localization を書く（ドット区切りキーに `ja` が無ければ止まる）。
- `l10n-lint.py` は `.stringsdata` の `value`（＝`defaultValue`）で抽出を照合し、ドット区切りキーには
  en の訳に加えて ja の値が `defaultValue` と一字一句同じであることを求める（`app-missing`）。
- キー名は `領域.種類.名前`（lowerCamel）。新しく分けるときもこの形にする。

| 元の日本語キー | 分けた箇所 | 新しいキー | 英訳 | 元のキーの英訳（そのまま残る箇所） |
|---|---|---|---|---|
| 表紙を再生成 | ライブラリ設定のメンテナンス（ローカル・リモート） | `settings.maintenance.regenerateCovers` | Regenerate Covers | Regenerate Cover（1 冊の右クリック） |
| スマートシェルフ | リモートのサイドバーのセクション見出し（ローカルの `SidebarView` には見出しが無い） | `sidebar.section.smartShelves` | Smart Shelves | Smart Shelf（編集シートの題） |
| 接続 | 共有設定のセクション見出し | `sharing.section.connection` | Connection | Connect（ボタン） |
| ラベル | ライブラリ設定のタブ名（ローカル・リモート） | `settings.tab.labels` | Labels | Label（グラントのラベル欄） |
| 変更 | リモートのサーバ名変更シートのボタン | `remote.server.rename` | Rename | Change（ロック設定のボタン） |
| 書籍が選択されていません | リモートの一括ダウンロードの要約文 | `remote.batch.noBooksSelected` | No books selected. | No Book Selected（詳細ペインの空状態） |
| 未読チェック | メニュー項目すべて（6 箇所。いずれもトグル） | `menu.toggleUnread` | Toggle Unread | （使われなくなった。カタログに Mark as Unread が残る） |
| 拡張子 | 設定 ▸ 表示 ▸ 外部ビューアの行（G64） | `settings.extensions.row` | File Extensions | （新規。下の列の見出しと分けた） |
| 拡張子 | シート「拡張子と種類」の列の見出し（G64） | `settings.extensions.column.extension` | Extension | （新規） |
| 種類 | シート「拡張子と種類」の列の見出しと Picker（G64） | `settings.extensions.category` | Category | Type（本の種類） |
| 削除 | シート「拡張子と種類」の行の削除ボタン（G64・アクセシビリティのラベルとヘルプも） | `settings.extensions.remove` | Remove | Delete |
| 表示 | トークンの伏せ字を解くボタン | `token.action.show` | Show | View（設定のタブ名・ツールバーの Picker） |
| 隠す | トークンを伏せ直すボタン | `token.action.hide` | Hide | （新規。上と対にした） |
