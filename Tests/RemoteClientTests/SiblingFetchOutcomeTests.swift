// SPDX-License-Identifier: MIT
import Testing
import Foundation
@testable import RemoteClient

/// G54-S3e 最終レビュー: `adjacentVolume` が投げたエラーの分類（巻送りの事前確認）。
@Suite("RemoteClientError.siblingFetchOutcome")
struct SiblingFetchOutcomeTests {
    @Test func lockedIsLocked() {
        #expect(RemoteClientError.libraryLocked.siblingFetchOutcome == .locked)
    }
    /// G74: 取り消しは「次の巻なし」ではない（呼び手は何も表示しない）。
    @Test func cancelledIsCancelled() {
        #expect(RemoteClientError.cancelled.siblingFetchOutcome == .cancelled)
    }
    @Test func notFoundIsUnavailable() {
        #expect(RemoteClientError.notFound.siblingFetchOutcome == .unavailable)
    }
    @Test func offlineIsUnavailable() {
        #expect(RemoteClientError.offline.siblingFetchOutcome == .unavailable)
    }
    @Test func timeoutIsUnavailable() {
        #expect(RemoteClientError.timeout.siblingFetchOutcome == .unavailable)
    }
    @Test func serverIsUnavailable() {
        #expect(RemoteClientError.server(500).siblingFetchOutcome == .unavailable)
    }
    @Test func decodingIsUnavailable() {
        #expect(RemoteClientError.decoding.siblingFetchOutcome == .unavailable)
    }
    @Test func badRequestIsUnavailable() {
        #expect(RemoteClientError.badRequest(nil).siblingFetchOutcome == .unavailable)
    }
}
