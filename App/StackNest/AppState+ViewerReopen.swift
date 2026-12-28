// SPDX-License-Identifier: MIT
import AppCore
import Foundation
import LibraryServer
import LibraryStore

/// 外部ビューアの頼みで、前に渡した本を同じビューアへ渡し直す。
extension AppState {
    /// 確かめの順は、開き直しの設定 → 券が今も有効か → 施錠 → 本と本の印 → 今のビューア → 用意 → 渡す。書庫が開いているかは呼び出し側が見る。
    ///
    /// 結果は返すだけで、画面には出さない。既読・最後に読んだ本・最近開いたライブラリ・お知らせも変えない。
    func reopenInExternalViewer(_ claim: ViewerReopenClaim) async -> ViewerReopenResult {
        // The same claim always gives the same ticket, so a different one later means the secret was replaced.
        // A replacement in the moment between the endpoint's check and this line goes unnoticed.
        let ticket = viewerHandoff.reopenTicket(claim)
        let book: BookRow
        switch checkReopen(claim, ticket: ticket) {
        case .refused(let refusal): return refusal
        case .ready(let found): book = found
        }
        let userExtensions = self.userExtensions()
        guard let viewer = await reopenViewer(for: book, userExtensions: userExtensions) else {
            // The viewer was already checked, so only a book with an added extension that can't be read gets here.
            // A missing file is a failure to prepare, as it is for the built-in formats.
            let exists = await Self.fileExists(book.path)
            if case .refused(let refusal) = checkReopen(claim, ticket: ticket) { return refusal }
            return exists ? .viewerChanged : .handoffFailed
        }
        let prepared: ExternalViewerHandoff.PreparedHandoff
        switch await prepareReopenHandoff(book, viewer: viewer, userExtensions: userExtensions) {
        case .failure(let failure): return reopenRefusal(for: failure, claim: claim, ticket: ticket)
        case .success(let item): prepared = item
        }
        // The book, the lock, the settings and the secret may have changed while the pages were being read.
        if case .refused(let refusal) = checkReopen(claim, ticket: ticket) { return refusal }
        if let failure = await deliverReopened(prepared, viewer: viewer) {
            return reopenRefusal(for: failure, claim: claim, ticket: ticket)
        }
        return .handedOver
    }

    private enum ReopenCheck {
        case ready(BookRow)
        case refused(ViewerReopenResult)
    }

    /// 頼みに応えてよいかを、今の状態で確かめる。用意の前と渡す直前の両方で使う（途中に中断は無い）。
    /// `ticket` は、頼みを受けたときに作った同じ中身の券。
    private func checkReopen(_ claim: ViewerReopenClaim, ticket: String?) -> ReopenCheck {
        guard viewerSettings.acceptsViewerReopen else { return .refused(.disabled) }
        guard let ticket, viewerHandoff.reopenTicket(claim) == ticket else { return .refused(.ticketInvalidated) }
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

    /// 用意・受け渡しの失敗を結果にする。待つ間に設定・券・施錠・本・ビューアが変わっていたら、失敗の種類によらずそちらを返す。
    private func reopenRefusal(for failure: ExternalViewerHandoff.Failure, claim: ViewerReopenClaim,
                               ticket: String?) -> ViewerReopenResult {
        if case .refused(let refusal) = checkReopen(claim, ticket: ticket) { return refusal }
        return Self.reopenResult(for: failure)
    }

    /// 応答の遅いボリュームで画面を止めないよう、MainActor の外で見る。
    private nonisolated static func fileExists(_ path: String?) async -> Bool {
        guard let path else { return false }
        return await Task.detached { FileManager.default.fileExists(atPath: path) }.value
    }

    static func reopenResult(for failure: ExternalViewerHandoff.Failure) -> ViewerReopenResult {
        switch failure {
        case .libraryLocked: .libraryLocked
        case .localEndpointNotRunning, .pageCountUnavailable, .tokenUnavailable, .unsupportedByServer,
             .referenceNotWritten, .launchFailed, .cancelled: .handoffFailed
        }
    }
}
