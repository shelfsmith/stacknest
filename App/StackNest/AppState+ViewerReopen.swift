// SPDX-License-Identifier: MIT
import AppCore
import LibraryServer
import LibraryStore

/// 外部ビューアの頼みで、前に渡した本を同じビューアへ渡し直す。
extension AppState {
    /// 確かめの順は、開き直しの設定 → 施錠 → 本と本の印 → 今のビューア → 用意 → 渡す。書庫が開いているかは呼び出し側が見る。
    ///
    /// 結果は返すだけで、画面には出さない。既読・最後に読んだ本・最近開いたライブラリ・お知らせも変えない。
    func reopenInExternalViewer(_ claim: ViewerReopenClaim) async -> ViewerReopenResult {
        let book: BookRow
        switch checkReopen(claim) {
        case .refused(let refusal): return refusal
        case .ready(let found): book = found
        }
        let userExtensions = self.userExtensions()
        guard let viewer = await reopenViewer(for: book, userExtensions: userExtensions) else { return .viewerChanged }
        let prepared: ExternalViewerHandoff.PreparedHandoff
        switch await prepareReopenHandoff(book, viewer: viewer, userExtensions: userExtensions) {
        case .failure(let failure): return reopenRefusal(for: failure)
        case .success(let item): prepared = item
        }
        // The book, the lock and the settings may have changed while the pages were being read.
        if case .refused(let refusal) = checkReopen(claim) { return refusal }
        if let failure = await deliverReopened(prepared, viewer: viewer) { return reopenRefusal(for: failure) }
        return .handedOver
    }

    private enum ReopenCheck {
        case ready(BookRow)
        case refused(ViewerReopenResult)
    }

    /// 頼みに応えてよいかを、今の状態で確かめる。用意の前と渡す直前の両方で使う（途中に中断は無い）。
    private func checkReopen(_ claim: ViewerReopenClaim) -> ReopenCheck {
        guard viewerSettings.acceptsViewerReopen else { return .refused(.disabled) }
        // Before looking the book up: a locked library must not reveal which books it has.
        if let refusal = reopenLockRefusal() { return .refused(refusal) }
        let book: BookRow?
        do { book = try database?.fetchBook(id: claim.bookID) } catch { return .refused(.libraryNotOpen) }
        guard let book, ViewerTokenRecord.bookStamp(dateAdded: book.dateAdded) == claim.bookStamp else {
            return .refused(.bookNotFound)
        }
        guard referenceViewer(for: book)?.declaration.bundleIdentifier == claim.viewerBundleIdentifier else {
            return .refused(.viewerChanged)
        }
        return .ready(book)
    }

    /// 施錠していて解錠していなければ `libraryLocked`、施錠の値を読めない（閉じかけを含む）なら `libraryNotOpen`。
    private func reopenLockRefusal() -> ViewerReopenResult? {
        switch handoffLockState() {
        case .open: nil
        case .locked: .libraryLocked
        case .unreadable: .libraryNotOpen
        }
    }

    /// 用意・受け渡しの失敗を結果にする。待つ間に施錠された・書庫が閉じたなら、失敗の種類によらずそちらを返す。
    private func reopenRefusal(for failure: ExternalViewerHandoff.Failure) -> ViewerReopenResult {
        reopenLockRefusal() ?? Self.reopenResult(for: failure)
    }

    static func reopenResult(for failure: ExternalViewerHandoff.Failure) -> ViewerReopenResult {
        switch failure {
        case .libraryLocked: .libraryLocked
        case .localEndpointNotRunning, .pageCountUnavailable, .tokenUnavailable, .unsupportedByServer,
             .referenceNotWritten, .launchFailed, .cancelled: .handoffFailed
        }
    }
}
