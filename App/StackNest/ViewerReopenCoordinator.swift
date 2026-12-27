// SPDX-License-Identifier: MIT
import AppCore
import Foundation
import LibraryServer

/// 外部ビューアからの「前に渡した本を開き直して」という頼みをまとめる。
///
/// 確かめの順は、設定 → 起動の途中 → 処理中の同じ頼みへの相乗り → 回数 → `reopen`。
/// `reopen` は要求とは別の Task で走らせるので、頼んだ側が接続を切っても最後まで進む。
@MainActor
final class ViewerReopenCoordinator {
    static let shared = ViewerReopenCoordinator(
        isEnabled: { ViewerSettings.shared.acceptsViewerReopen },
        isRestoring: { StartupRestoreTracker.shared.isRestoring },
        reopen: { await ViewerReopenCoordinator.reopen($0) })

    /// 回数を数える幅。
    private static let rateWindow: Duration = .seconds(60)

    private let isEnabled: () -> Bool
    private let isRestoring: () -> Bool
    private let reopen: (ViewerReopenClaim) async -> ViewerReopenResult
    private let replyLimit: Duration
    private let maxPerMinute: Int
    private let now: () -> ContinuousClock.Instant

    /// 処理中の頼みと、その結果を待つ要求。`reopen` が終わったときだけ消す。
    private var inFlight: [ViewerReopenClaim: [UUID: Waiter]] = [:]
    /// `reopen` を始めた時刻（古い順）。
    private var starts: [ContinuousClock.Instant] = []

    private struct Waiter {
        let continuation: CheckedContinuation<ViewerReopenResult, Never>
        let timeout: Task<Void, Never>
    }

    init(isEnabled: @escaping () -> Bool, isRestoring: @escaping () -> Bool,
         reopen: @escaping (ViewerReopenClaim) async -> ViewerReopenResult,
         replyLimit: Duration = .seconds(10), maxPerMinute: Int = 30,
         now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.isEnabled = isEnabled
        self.isRestoring = isRestoring
        self.reopen = reopen
        self.replyLimit = replyLimit
        self.maxPerMinute = maxPerMinute
        self.now = now
    }

    /// 頼みを 1 つ受ける。`replyLimit` までに終わらなければ `preparing` を返し、`reopen` は続ける。
    func handle(_ claim: ViewerReopenClaim) async -> ViewerReopenResult {
        guard isEnabled() else { return .disabled }
        guard !isRestoring() else { return .starting }
        if inFlight[claim] == nil {
            if let retryAfter = secondsUntilNextStart() { return .tooManyRequests(retryAfter: retryAfter) }
            start(claim)
        }
        return await reply(for: claim)
    }

    /// `shared` が使う入口。書庫は、127.0.0.1 の口が使うのと同じ配信の一覧から UUID で選び、その窓に渡し直させる。
    /// 同じ UUID の書庫がいくつも開いているとき、口と違う書庫を選ぶと、渡した鍵で本を読めない。
    static func reopen(_ claim: ViewerReopenClaim) async -> ViewerReopenResult {
        guard let served = ServedLibraryPublisher.directory.libraries(sharedRemotelyOnly: false)
                .first(where: { $0.uuid == claim.libraryUUID }),
              let state = AppState.activeInstances.allObjects.first(where: {
                  !$0.isClosing && $0.bundleURL == served.bundleURL
              }) else { return .libraryNotOpen }
        return await state.reopenInExternalViewer(claim)
    }

    // MARK: - 回数

    /// 今は始められないとき、始められるまでの秒数（1〜60）。始められるなら nil。
    private func secondsUntilNextStart() -> Int? {
        let time = now()
        starts.removeAll { time - $0 >= Self.rateWindow }
        guard starts.count >= maxPerMinute else { return nil }
        let wait = starts.first.map { Self.rateWindow - (time - $0) } ?? Self.rateWindow
        let (seconds, fraction) = wait.components
        return min(max(Int(seconds) + (fraction > 0 ? 1 : 0), 1), 60)
    }

    // MARK: - 処理中の頼み

    private func start(_ claim: ViewerReopenClaim) {
        starts.append(now())
        inFlight[claim] = [:]
        // Not tied to any request: a cancelled request must not stop the work.
        Task {
            let result = await reopen(claim)
            for waiter in (inFlight.removeValue(forKey: claim) ?? [:]).values {
                waiter.timeout.cancel()
                waiter.continuation.resume(returning: result)
            }
        }
    }

    /// 処理中の頼みの結果を、`replyLimit` まで待つ。
    /// `inFlight` を確かめてから待ちを登録するまでの間に、ほかの処理は割り込まない（どちらも MainActor で、途中に中断が無い）。
    private func reply(for claim: ViewerReopenClaim) async -> ViewerReopenResult {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard inFlight[claim] != nil else {
                    // Never drop the continuation, even if the record is unexpectedly gone.
                    assertionFailure("no reopen in progress for this request")
                    continuation.resume(returning: .preparing)
                    return
                }
                let limit = replyLimit
                let timeout = Task {
                    guard (try? await Task.sleep(for: limit)) != nil else { return }
                    stopWaiting(id, for: claim)
                }
                inFlight[claim]?[id] = Waiter(continuation: continuation, timeout: timeout)
            }
        } onCancel: {
            Task { @MainActor in self.stopWaiting(id, for: claim) }
        }
    }

    /// 1 つの要求だけ、待つのをやめて `preparing` を返す。もう返事をした要求には何もしない。
    private func stopWaiting(_ id: UUID, for claim: ViewerReopenClaim) {
        guard let waiter = inFlight[claim]?.removeValue(forKey: id) else { return }
        waiter.timeout.cancel()
        waiter.continuation.resume(returning: .preparing)
    }

    // MARK: - 試験用（読み取りだけ）

    var inFlightCountForTesting: Int { inFlight.count }
    var waitingCountForTesting: Int { inFlight.values.reduce(0) { $0 + $1.count } }
}
