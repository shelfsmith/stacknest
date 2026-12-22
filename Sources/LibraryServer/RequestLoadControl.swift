// SPDX-License-Identifier: MIT

/// 重い要求を抑える部品の組。複数の口が同じものを受け取ると、枠も口をまたいで 1 組になる。
public final class RequestLoadControl: Sendable {
    /// サーバの上限はすべてここから読む。
    public let limits: RequestLimits
    /// 検索の順番待ち。lane は書庫の UUID。
    let searches: FairWorkGate
    /// 画像の順番待ち。lane は `"images"` の 1 本だけ。
    let images: FairWorkGate
    /// 書庫の走査が進んでいる印。
    let scans = LibraryScanFlag()

    public init(limits: RequestLimits = RequestLimits()) {
        self.limits = limits
        searches = FairWorkGate(limitPerLane: limits.searchesPerLibrary,
                                maxWaitingPerPrincipal: limits.maxWaitingPerPrincipal)
        images = FairWorkGate(limitPerLane: limits.imageWorkers,
                              maxWaitingPerPrincipal: limits.maxWaitingPerPrincipal)
    }
}

/// 走査を書庫ごとに 1 本に抑える印。
actor LibraryScanFlag {
    private var running: Set<String> = []

    /// 印を立てる。すでに立っていれば false（呼び出し側は走査を始めず、`end` も呼ばない）。
    func begin(_ uuid: String) -> Bool { running.insert(uuid).inserted }

    func end(_ uuid: String) { running.remove(uuid) }
}
