// SPDX-License-Identifier: MIT
import Testing
import Foundation
import Observation
import AppCore
@testable import StackNest

/// 設定「外部ビューアからの開き直しを許可する」と「前に渡した本を開き直せないようにする」の処理。
/// 秘密と券は、失敗の文に出ないよう、比べた結果（Bool）だけを `#expect` に渡す。
@Suite("外部ビューアからの開き直しの設定")
@MainActor
struct ViewerReopenSettingTests {
    private let bag = TemporaryDefaultsBag()
    private let defaults: UserDefaults
    private let settings: ViewerSettings
    private let setting: ViewerReopenSetting

    init() {
        defaults = bag.make("viewer-reopen-setting")
        settings = ViewerSettings(defaults: defaults)
        settings.syncsReadingPositionWithExternalViewer = true
        setting = ViewerReopenSetting(settings: settings, defaults: defaults)
    }

    private let claim = ViewerReopenClaim(libraryUUID: "test-library", bookID: 1, bookStamp: "added:1",
                                          viewerBundleIdentifier: "com.example.viewer")

    private var secret: Data? { ServerPreferences.viewerReopenSecretIfPresent(defaults: defaults) }

    private func newTicket() -> String? {
        ExternalViewerHandoff.signedReopenTicket(for: claim, settings: settings, defaults: defaults)
    }

    /// 今の秘密で券が通るか。
    private func accepts(_ ticket: String) -> Bool {
        guard let secret else { return false }
        return ViewerReopenTicketSigner(secret: secret).claim(from: ticket) == claim
    }

    @Test func turningOnCreatesTheSecret() {
        let before = secret == nil
        #expect(before)
        setting.setAllowed(true)
        #expect(settings.allowsReopenFromExternalViewer)
        let hasSecret = secret != nil
        #expect(hasSecret)
        let hasTicket = newTicket() != nil
        #expect(hasTicket)
    }

    /// 値が変わったと知らされた時点で、秘密はもうある（オンなのに券を作れない間が無い）。
    @Test func secretExistsBeforeTheValueChanges() {
        nonisolated(unsafe) let defaults = defaults
        nonisolated(unsafe) var hadSecret = false
        withObservationTracking {
            _ = settings.allowsReopenFromExternalViewer
        } onChange: {
            // Called synchronously, just before the new value is stored.
            hadSecret = ServerPreferences.viewerReopenSecretIfPresent(defaults: defaults) != nil
        }
        setting.setAllowed(true)
        #expect(hadSecret)
    }

    @Test func turningOnKeepsAnExistingSecret() {
        let existing = ServerPreferences.ensureViewerReopenSecret(defaults: defaults)
        setting.setAllowed(true)
        let unchanged = secret == existing
        #expect(unchanged)
    }

    /// オフにしても秘密は残り、オンに戻せば前の券がまた通る。
    @Test func turningOffKeepsTheSecret() throws {
        setting.setAllowed(true)
        let existing = secret
        let ticket = try #require(newTicket())
        setting.setAllowed(false)
        #expect(!settings.allowsReopenFromExternalViewer)
        let kept = existing != nil && secret == existing
        #expect(kept)
        let noTicketWhileOff = newTicket() == nil
        #expect(noTicketWhileOff)
        setting.setAllowed(true)
        let stillAccepted = accepts(ticket)
        #expect(stillAccepted)
    }

    @Test func turningOffDoesNotCreateASecret() {
        setting.setAllowed(false)
        let none = secret == nil
        #expect(none)
    }

    @Test func invalidatingRefusesEarlierTicketsOnly() throws {
        setting.setAllowed(true)
        let old = try #require(newTicket())
        let acceptedBefore = accepts(old)
        #expect(acceptedBefore)
        setting.invalidateTickets()
        let acceptedAfter = accepts(old)
        #expect(!acceptedAfter)
        let new = try #require(newTicket())
        let newAccepted = accepts(new)
        #expect(newAccepted)
        #expect(settings.allowsReopenFromExternalViewer)
    }

    @Test(arguments: [(true, true), (true, false), (false, true), (false, false)])
    func invalidatingNeedsBothSettings(syncs: Bool, allows: Bool) {
        settings.syncsReadingPositionWithExternalViewer = syncs
        settings.allowsReopenFromExternalViewer = allows
        #expect(setting.canInvalidateTickets == (syncs && allows))
        #expect(setting.canChangeAllowed == syncs)
    }

    /// 同期をオフにしても、開き直しの設定の値は残る。
    @Test func turningSyncOffKeepsTheValue() {
        setting.setAllowed(true)
        settings.syncsReadingPositionWithExternalViewer = false
        #expect(settings.allowsReopenFromExternalViewer)
        #expect(!settings.acceptsViewerReopen)
    }
}
