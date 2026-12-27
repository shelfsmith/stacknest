// SPDX-License-Identifier: MIT
import Foundation
import Testing
import StackNestTestSupport
@testable import AppCore

@Suite("外部ビューアの開き直しの券")
struct ViewerReopenTicketTests {
    private let claim = ViewerReopenClaim(
        libraryUUID: "6F9619FF-8B86-D011-B42D-00C04FC964FF", bookID: 42,
        bookStamp: "added:1800000000", viewerBundleIdentifier: "com.example.viewer")

    private func signer(_ byte: UInt8 = 1) -> ViewerReopenTicketSigner {
        ViewerReopenTicketSigner(secret: Data(repeating: byte, count: 32))
    }

    private func makeReference(book: String) throws -> StackNestBookReference {
        try StackNestBookReference(
            version: 1, title: "Example Book", bookURL: try #require(URL(string: book)), token: "read-token",
            expiresAt: Date(timeIntervalSince1970: 1_800_000_000), pageCount: 180, direction: .rightToLeft,
            startPage: 41, handoff: nil)
    }

    /// `print`・`String(reflecting:)`・`dump` に出る文字列。
    private func printed(_ value: Any) -> [String] {
        var dumped = ""
        dump(value, to: &dumped)
        return ["\(value)", String(reflecting: value), dumped]
    }

    // MARK: - 券

    @Test func ticketRoundTrips() throws {
        let s = signer()
        let t = try #require(s.ticket(for: claim))
        #expect(s.claim(from: t) == claim)
        // The viewer kit accepts this form.
        #expect(try makeReference(book: "http://127.0.0.1:50123/b").with(reopenTicketToken: t).reopenTicket != nil)
    }

    @Test func nonASCIIValuesRoundTrip() throws {
        let s = signer()
        let c = ViewerReopenClaim(libraryUUID: "書庫/1", bookID: Int.max, bookStamp: "added:-1",
                                  viewerBundleIdentifier: "com.example.ビューア")
        let t = try #require(s.ticket(for: c))
        #expect(s.claim(from: t) == c)
        #expect(try makeReference(book: "http://127.0.0.1:50123/b").with(reopenTicketToken: t).reopenTicket != nil)
    }

    /// 保存済みの券が後の版でも通るように、形を固定する（鍵の順・署名の対象）。
    @Test func sameClaimAlwaysGivesTheSameTicket() throws {
        let first = try #require(signer().ticket(for: claim))
        for _ in 0..<20 { #expect(signer().ticket(for: claim) == first) }
        let payload = try #require(first.split(separator: ".").first)
        let json = #"{"bookID":42,"bookStamp":"added:1800000000","libraryUUID":"6F9619FF-8B86-D011-B42D-00C04FC964FF","viewerBundleIdentifier":"com.example.viewer"}"#
        let expected = Data(json.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        #expect(String(payload) == expected)
    }

    @Test func everySingleCharacterChangeIsRefused() throws {
        let s = signer()
        let t = try #require(s.ticket(for: claim))
        for i in t.indices {
            var c = t
            c.replaceSubrange(i...i, with: t[i] == "A" ? "B" : "A")
            #expect(s.claim(from: c) == nil)
        }
    }

    /// 32 バイトの base64url は末尾の文字に 2 ビットの余りがある。余りだけが違う文字列も通さない。
    @Test func unusedTrailingBitsAreRefused() throws {
        let s = signer()
        let t = try #require(s.ticket(for: claim))
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        let last = try #require(t.last.flatMap { alphabet.firstIndex(of: $0) })
        #expect(last % 4 == 0)
        for extra in 1...3 {
            #expect(s.claim(from: String(t.dropLast()) + String(alphabet[last + extra])) == nil)
        }
    }

    @Test func anotherSecretIsRefused() throws {
        let t = try #require(signer(1).ticket(for: claim))
        #expect(signer(2).claim(from: t) == nil)
    }

    @Test func malformedTicketsAreRefused() throws {
        let s = signer()
        let t = try #require(s.ticket(for: claim))
        let parts = t.split(separator: ".").map(String.init)
        let malformed: [String] = [
            "", ".", "..", "a..b", ".\(parts[1])", "\(parts[0]).", parts[0], "\(t).", ".\(t)", "\(t).\(parts[1])",
            "\(parts[0])..\(parts[1])", "\(t)=", " \(t)", "\(t)\n", "\(t)\u{301}",
            String(repeating: "A", count: 2049),
            String(repeating: "A", count: 2049 - 1 - parts[1].count) + "." + parts[1],
        ]
        for value in malformed { #expect(s.claim(from: value) == nil) }
    }

    /// 上限ちょうどまでは作れて読め、超えるなら作らない。
    @Test func ticketsOverTheLimitAreNotMade() throws {
        let s = signer()
        var longest = 0
        var refused = false
        for length in 1300...1500 {
            let c = ViewerReopenClaim(libraryUUID: "u", bookID: 1, bookStamp: "s",
                                      viewerBundleIdentifier: String(repeating: "a", count: length))
            if let t = s.ticket(for: c) {
                #expect(!refused)
                #expect(s.claim(from: t) == c)
                longest = max(longest, t.utf8.count)
            } else {
                refused = true
            }
        }
        #expect(refused)
        #expect(longest == 2048)
    }

    // MARK: - 伏せ字

    @Test func signerNeverPrintsItsSecret() {
        #expect(printed(signer(1)) == printed(signer(2)))
        for text in printed(signer(1)) { #expect(text.contains("<redacted>")) }
        #expect(printed([signer(1)]) == printed([signer(2)]))
    }

    @Test func claimNeverPrintsItsValues() {
        let other = ViewerReopenClaim(libraryUUID: "other", bookID: 7, bookStamp: "added:1",
                                      viewerBundleIdentifier: "com.example.other")
        #expect(printed(claim) == printed(other))
    }

    // MARK: - 秘密の保存

    private static let secretKey = "viewer_reopen_secret"

    @Test func readingTheSecretNeverCreatesIt() {
        let temp = TemporaryDefaults("viewer-reopen")
        defer { temp.remove() }
        #expect(ServerPreferences.viewerReopenSecretIfPresent(defaults: temp.defaults) == nil)
        #expect(temp.defaults.object(forKey: Self.secretKey) == nil)
    }

    @Test func ensuredSecretIsKeptAndRegenerationReplacesIt() {
        let temp = TemporaryDefaults("viewer-reopen")
        defer { temp.remove() }
        let first = ServerPreferences.ensureViewerReopenSecret(defaults: temp.defaults)
        #expect(first.count == 32)
        #expect(ServerPreferences.ensureViewerReopenSecret(defaults: temp.defaults) == first)
        #expect(ServerPreferences.viewerReopenSecretIfPresent(defaults: temp.defaults) == first)
        let second = ServerPreferences.regenerateViewerReopenSecret(defaults: temp.defaults)
        #expect(second.count == 32)
        #expect(second != first)
        #expect(ServerPreferences.viewerReopenSecretIfPresent(defaults: temp.defaults) == second)
    }

    @Test func malformedStoredSecretReadsAsMissing() {
        let values: [Any] = [Data(), Data(repeating: 1, count: 31), Data(repeating: 1, count: 33), "text"]
        for value in values {
            let temp = TemporaryDefaults("viewer-reopen")
            defer { temp.remove() }
            temp.defaults.set(value, forKey: Self.secretKey)
            #expect(ServerPreferences.viewerReopenSecretIfPresent(defaults: temp.defaults) == nil)
            #expect((temp.defaults.object(forKey: Self.secretKey) as? NSObject) == (value as? NSObject))
            let made = ServerPreferences.ensureViewerReopenSecret(defaults: temp.defaults)
            #expect(made.count == 32)
            #expect(ServerPreferences.viewerReopenSecretIfPresent(defaults: temp.defaults) == made)
        }
    }

    // MARK: - 設定

    @Test @MainActor func reopenSettingDefaultsOffAndPersists() {
        let temp = TemporaryDefaults("viewer-reopen")
        defer { temp.remove() }
        let s = ViewerSettings(defaults: temp.defaults)
        #expect(s.allowsReopenFromExternalViewer == false)
        s.allowsReopenFromExternalViewer = true
        #expect(temp.defaults.bool(forKey: "viewer_allows_reopen") == true)
        #expect(ViewerSettings(defaults: temp.defaults).allowsReopenFromExternalViewer == true)
    }

    @Test @MainActor func reopenNeedsBothSettings() {
        let temp = TemporaryDefaults("viewer-reopen")
        defer { temp.remove() }
        let s = ViewerSettings(defaults: temp.defaults)
        for (allows, syncs) in [(false, false), (false, true), (true, false), (true, true)] {
            s.allowsReopenFromExternalViewer = allows
            s.syncsReadingPositionWithExternalViewer = syncs
            #expect(s.acceptsViewerReopen == (allows && syncs))
        }
    }
}
