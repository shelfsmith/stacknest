// SPDX-License-Identifier: MIT
import Foundation
import LibraryServerAPI

/// サーバが 1 つの要求・主体・接続に許す量。上限の数はここにだけ書く。
public struct RequestLimits: Sendable {
    // MARK: 順番待ち

    /// 1 つの主体が 1 つの列に並べられる要求の数。
    public var maxWaitingPerPrincipal = 16
    /// 要求が届いてから処理が始まるまでの上限。
    public var maxWait: Duration = .seconds(7)
    /// 1 つの書庫で同時に走らせる検索の数。
    public var searchesPerLibrary = 1
    /// 同時に走らせる画像の処理の数（Mac 全体）。
    public var imageWorkers = max(2, ProcessInfo.processInfo.activeProcessorCount / 2)
    /// 混雑で断るときに `Retry-After` で伝える秒数。
    public var retryAfterSeconds = RequestLimitCode.defaultRetryAfterSeconds

    // MARK: 要求の中の数と長さ

    /// 絞り込みの 1 列に渡せる値の数。
    public var filterValuesPerColumn = 50
    /// `browse` に渡せる要素の数。
    public var browseConstraints = 16
    /// 1 つのスマート棚の条件の数。
    public var smartShelfRules = 50
    /// 1 つの書庫の棚の数。
    public var shelvesPerLibrary = 200
    /// 書名などの短い項目の長さ（Unicode スカラー）。
    public var shortText = 1_000
    /// メモの長さ（Unicode スカラー）。
    public var memoText = 10_000

    // MARK: 本と画像

    /// 開いたまま保持する本の数。
    public var openBooks = 16
    /// 受け取る表紙の画素数。
    public var coverPixels = 100_000_000

    // MARK: 接続

    /// 1 つの口の接続の総数。
    public var maxConnections = 128
    /// 通信の無い接続を切るまでの時間。
    public var idleTimeout: Duration = .seconds(30)
    /// 1 つの主体が開けるライブ同期の数。
    public var eventStreamsPerPrincipal = 16
    /// ライブ同期 1 本の送り待ちの数。まとめて編集した分の通知は、読み手が動き出す前に一度に届くので、余裕を持たせる。
    public var eventBuffer = 1_024
    /// 送り残しが少しも進まない接続を切るまでの時間（どの応答にも使う）。
    public var writeStallTimeout: Duration = .seconds(60)
    /// ファイルと大きい応答の本体を 1 回に送る大きさ。
    public var fileChunkBytes = 128 * 1_024

    public init() {}
}
