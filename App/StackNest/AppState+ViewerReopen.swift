// SPDX-License-Identifier: MIT
import AppCore
import LibraryServer
import LibraryStore

/// 外部ビューアの頼みで、前に渡した本を同じビューアへ渡し直す。
extension AppState {
    /// 確かめの順は、施錠 → 本と本の印 → 今のビューア → 用意 → 渡す。書庫が開いているかは呼び出し側が見る。
    ///
    /// 結果は返すだけで、画面には出さない。既読・最後に読んだ本・最近開いたライブラリ・お知らせも変えない。
    func reopenInExternalViewer(_ claim: ViewerReopenClaim) async -> ViewerReopenResult {
        // Before looking the book up: a locked library must not reveal which books it has.
        if let refusal = reopenLockRefusal() { return refusal }
        let book: BookRow?
        do { book = try database?.fetchBook(id: claim.bookID) } catch { return .libraryNotOpen }
        guard let book, ViewerTokenRecord.bookStamp(dateAdded: book.dateAdded) == claim.bookStamp else {
            return .bookNotFound
        }
        guard let viewer = await reopenViewer(for: book),
              viewer.declaration.bundleIdentifier == claim.viewerBundleIdentifier else { return .viewerChanged }
        switch await prepareReopenHandoff(book, viewer: viewer) {
        case .failure(let failure):
            return reopenRefusal(for: failure)
        case .success(let prepared):
            if let failure = await deliverReopened(prepared, viewer: viewer) { return reopenRefusal(for: failure) }
            return .handedOver
        }
    }

    /// 施錠していて解錠していなければ `libraryLocked`、施錠の値を読めない（閉じかけを含む）なら `libraryNotOpen`。
    private func reopenLockRefusal() -> ViewerReopenResult? {
        switch handoffLockState() {
        case .open: nil
        case .locked: .libraryLocked
        case .unreadable: .libraryNotOpen
        }
    }

    /// 用意・受け渡しの失敗を結果にする。用意の側は、施錠の値を読めないときも `libraryLocked`、途中で書庫が閉じたときは
    /// `tokenUnavailable` を返すので、ここで見分け直す。
    private func reopenRefusal(for failure: ExternalViewerHandoff.Failure) -> ViewerReopenResult {
        if failure == .libraryLocked || failure == .tokenUnavailable, let refusal = reopenLockRefusal() { return refusal }
        return Self.reopenResult(for: failure)
    }

    static func reopenResult(for failure: ExternalViewerHandoff.Failure) -> ViewerReopenResult {
        switch failure {
        case .libraryLocked: .libraryLocked
        case .localEndpointNotRunning, .pageCountUnavailable, .tokenUnavailable, .unsupportedByServer,
             .referenceNotWritten, .launchFailed, .cancelled: .handoffFailed
        }
    }
}
