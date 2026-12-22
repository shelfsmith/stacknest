// SPDX-License-Identifier: MIT
import Foundation
import LibraryServerAPI

/// G62b: イベントの対象書庫を、このハブがどう扱うか。
public enum LiveEventLibraryState: Sendable, Equatable {
    /// データソースが配信していない（共有 OFF・共有したことがない・閉じた）。イベントは送らない。
    case unserved
    /// 配信中・無施錠。そのまま送る。
    case unlocked
    /// 配信中・施錠（または施錠の状態を読めない）。`bookChanged` を丸めて送る。
    case locked
}

/// SSE 購読者へライブイベントを配信するハブ。購読ごとに scope を保持し、
/// publish 時に scope.allows(event.library) を満たす購読者にのみ yield する。
/// G62b: 配信していない書庫のイベントは、scope にかかわらず誰にも送らない。
public actor EventHub {
    private struct Subscriber {
        let scope: GrantScope
        /// 数の上限を数える主体。数えない購読では nil。
        let principal: String?
        let continuation: AsyncStream<LiveEvent>.Continuation
    }
    private var subscribers: [UUID: Subscriber] = [:]
    /// G23 (#15)・G62b: 対象ライブラリを配信しているか・施錠中かを問い合わせる。
    /// 配信していなければ送らず、施錠庫のイベントは粒度を落として配信する（下記 `coarsenIfLocked`）。
    /// 判定は `LibraryResolver.resolve` と同じデータソース（`servedLibraries()`）に拠る。
    private let libraryState: @Sendable (String) async -> LiveEventLibraryState
    /// 施錠庫の保守のイベントの数（`done`・`total`・`count`）を 0 にするか（`LibraryServerConfig.hidesLockedLibraryCounts`）。
    private let hidesLockedCounts: Bool
    /// 主体ごとの購読の数と、送り待ちの数。
    private let limits: RequestLimits

    /// 既定は「すべて配信中・無施錠」（データソースを持たない単体テスト用）。
    /// `hidesLockedCounts` が true なら、施錠庫の保守のイベントの数を 0 にして種類だけ流す。
    /// `limits` からは、主体ごとの購読の数と送り待ちの数を読む。
    public init(libraryState: @escaping @Sendable (String) async -> LiveEventLibraryState = { _ in .unlocked },
                hidesLockedCounts: Bool = true, limits: RequestLimits = RequestLimits()) {
        self.libraryState = libraryState
        self.hidesLockedCounts = hidesLockedCounts
        self.limits = limits
    }

    /// G23 の形（施錠だけを問う）。すべての書庫を配信中として扱う（単体テスト用）。
    public init(isLibraryLocked: @escaping @Sendable (String) async -> Bool) {
        self.libraryState = { await isLibraryLocked($0) ? .locked : .unlocked }
        self.hidesLockedCounts = true
        self.limits = RequestLimits()
    }

    /// 数の上限を見ずに購読する。
    public func subscribe(scope: GrantScope) -> (id: UUID, stream: AsyncStream<LiveEvent>) {
        addSubscriber(scope: scope, principal: nil)
    }

    /// `principal` の購読が上限に達していれば nil。`unsubscribe` するまで 1 本に数える。
    public func subscribe(scope: GrantScope, principal: String) -> (id: UUID, stream: AsyncStream<LiveEvent>)? {
        // Counting the live entries keeps the number right however often a stream is unsubscribed.
        guard subscribers.values.count(where: { $0.principal == principal }) < limits.eventStreamsPerPrincipal else {
            return nil
        }
        return addSubscriber(scope: scope, principal: principal)
    }

    /// 送り待ちがあふれた購読は `publish` が終える。
    private func addSubscriber(scope: GrantScope, principal: String?) -> (id: UUID, stream: AsyncStream<LiveEvent>) {
        let id = UUID()
        let (stream, continuation) = AsyncStream<LiveEvent>.makeStream(
            bufferingPolicy: .bufferingOldest(limits.eventBuffer))
        subscribers[id] = Subscriber(scope: scope, principal: principal, continuation: continuation)
        return (id, stream)
    }

    /// G23 (#15): 施錠判定のため `async` になった。
    ///
    /// この `await` は actor のサスペンドポイントなので、判定を待つ間に別の `publish` が
    /// 割り込み、**配信順序が publish 順と入れ替わりうる**。クライアントは個々のイベントを
    /// 差分適用するのではなく「変更があった」ことを合図にデバウンス付きで再取得する設計
    /// （web は `livesync.js` の `scheduleReload`）なので、順序が入れ替わっても最終状態は
    /// 同じところへ収束する。順序に意味を持たせるイベントを追加する場合はここを見直すこと。
    ///
    /// G62b: 書庫に紐づくイベント（`.connected` 以外のすべて）は、対象書庫を今配信していなければ落とす。
    /// 以前は scope だけで絞っていたため、scope `.all` の購読者に共有していない書庫の UUID・本の ID・
    /// 編集の時刻が流れ、施錠して共有していた書庫の共有を切ると丸めも外れていた。
    /// App の全 publisher（`ServerController.publishLiveEvent`）、コアの更新系の道、共有のメンテナンス
    /// fanout のどれもこの関数を通るので、ここ 1 か所で全部を覆う。
    public func publish(_ event: LiveEvent) async {
        if case .connected = event { return }   // サーバは emit しない（クライアント合成）
        let state = await libraryState(event.library)
        guard state != .unserved else { return }
        let delivered = coarsenIfLocked(event, state: state)
        for (id, sub) in subscribers where sub.scope.allows(delivered.library) {
            // Only the stream that fell behind ends; the others are not affected.
            if !sub.continuation.yieldOrFinish(delivered) { subscribers.removeValue(forKey: id) }
        }
    }

    /// G23 (#15): 施錠庫の `bookChanged` は `bookID` を落として `structureChanged` に丸める。
    ///
    /// `bookID` は連番のため、未解錠のクライアントに流れると蔵書数の概算が漏れる。
    /// 配信自体は止めない — 止めると解錠して見ている最中もライブ同期が効かず手動リロードが要る。
    /// 丸めても実害はない: クライアントは「変わった」と知って再取得し、その取得は
    /// `LibraryResolver.resolve` のロック判定を通るため、未解錠なら 403 で弾かれる。
    ///
    /// 保守のイベントは、`hidesLockedCounts` のとき数（`done`・`total`・`count`）を 0 にして種類だけ流す
    /// （数から蔵書数の概算が分かるため）。数は `maintenance/status` で取る（resolver の施錠の門を通る）。
    private func coarsenIfLocked(_ event: LiveEvent, state: LiveEventLibraryState) -> LiveEvent {
        guard state == .locked else { return event }
        switch event {
        case .bookChanged(let library, _):
            return .structureChanged(library: library)
        case .maintenanceProgress(let library, let job, _, _) where hidesLockedCounts:
            return .maintenanceProgress(library: library, job: job, done: 0, total: 0)
        case .maintenanceFinished(let library, let job, let outcome, _) where hidesLockedCounts:
            return .maintenanceFinished(library: library, job: job, outcome: outcome, count: 0)
        default:
            return event
        }
    }

    public func unsubscribe(_ id: UUID) {
        subscribers.removeValue(forKey: id)?.continuation.finish()
    }
}

extension AsyncStream.Continuation where Element: Sendable {
    /// 送り待ちに足す。あふれたら、溜めた分を残して流れを終える（溜めた分は届き、その後に終わる）。
    /// 一部だけを捨てて続けると、クライアントは落ちた通知に気づけない。終えれば、張り直しで全部を読み直す。
    /// 流れが終わっていれば false。
    func yieldOrFinish(_ element: Element) -> Bool {
        switch yield(element) {
        case .enqueued: return true
        case .dropped:
            finish()
            return false
        case .terminated: return false
        @unknown default: return true
        }
    }
}

/// `GET /events` の 1 本の購読。最後の参照が消えたときに解除する。
/// 応答の本体に持たせると、本体が終わっても、途中で失敗しても、始まらずに捨てられても、購読と数が残らない。
final class EventSubscription: Sendable {
    let events: AsyncStream<LiveEvent>
    private let hub: EventHub
    private let id: UUID

    /// 主体の購読が上限に達していれば nil。
    init?(hub: EventHub, scope: GrantScope, principal: String) async {
        guard let (id, stream) = await hub.subscribe(scope: scope, principal: principal) else { return nil }
        events = stream
        self.hub = hub
        self.id = id
    }

    deinit { Task { [hub, id] in await hub.unsubscribe(id) } }
}
