// SPDX-License-Identifier: MIT
import Testing
import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOEmbedded
import AppCore
@testable import LibraryServer
@testable import StackNest

/// 外部ビューアの開き直しの頼みのまとめ方（設定・起動の途中・相乗り・回数・返事の時間）。
@Suite("開き直しの頼みのまとめ役")
@MainActor
struct ViewerReopenCoordinatorTests {
    /// 試験の間は来ない返事の期限。
    private static let farLimit: Duration = .seconds(600)

    private func claim(_ bookID: Int = 1) -> ViewerReopenClaim {
        ViewerReopenClaim(libraryUUID: "test-library", bookID: bookID, bookStamp: "added:1",
                          viewerBundleIdentifier: "com.example.viewer")
    }

    /// 設定・起動の途中・時計・`reopen` の代わり。`reopen` は `isOpen` でなければ `open()` まで待つ。
    @MainActor final class Fixture {
        var enabled = true
        var restoring = false
        var time = ContinuousClock.now
        var started: [Int] = []
        var finished: [Int] = []
        var sawCancellation = false
        private var isOpen: Bool
        private var waiting: [CheckedContinuation<Void, Never>] = []

        init(open: Bool = true) { isOpen = open }

        func open() {
            isOpen = true
            for w in waiting { w.resume() }
            waiting = []
        }

        func reopen(_ claim: ViewerReopenClaim) async -> ViewerReopenResult {
            started.append(claim.bookID)
            if !isOpen { await withCheckedContinuation { waiting.append($0) } }
            sawCancellation = sawCancellation || Task.isCancelled
            finished.append(claim.bookID)
            return .handedOver
        }

        func coordinator(replyLimit: Duration = ViewerReopenCoordinatorTests.farLimit) -> ViewerReopenCoordinator {
            ViewerReopenCoordinator(isEnabled: { self.enabled }, isRestoring: { self.restoring },
                                    reopen: { await self.reopen($0) }, replyLimit: replyLimit,
                                    now: { self.time })
        }
    }

    // MARK: - 設定と起動の途中

    @Test func disabledComesFirst() async {
        let f = Fixture()
        f.enabled = false
        f.restoring = true
        let c = f.coordinator()
        #expect(await c.handle(claim()) == .disabled)
        #expect(f.started.isEmpty)
    }

    /// 設定は頼みのたびに読む。
    @Test func settingIsReadForEveryRequest() async {
        let bag = TemporaryDefaultsBag()
        let settings = ViewerSettings(defaults: bag.make("viewer-reopen"))
        let f = Fixture()
        let c = ViewerReopenCoordinator(isEnabled: { settings.acceptsViewerReopen }, isRestoring: { false },
                                        reopen: { await f.reopen($0) })
        #expect(await c.handle(claim()) == .disabled)
        settings.syncsReadingPositionWithExternalViewer = true
        settings.allowsReopenFromExternalViewer = true
        #expect(await c.handle(claim()) == .handedOver)
        settings.allowsReopenFromExternalViewer = false
        #expect(await c.handle(claim()) == .disabled)
        #expect(f.started == [1])
    }

    @Test func startingWhileRestoring() async {
        let f = Fixture()
        f.restoring = true
        let c = f.coordinator()
        #expect(await c.handle(claim()) == .starting)
        #expect(f.started.isEmpty)
        f.restoring = false
        #expect(await c.handle(claim()) == .handedOver)
    }

    // MARK: - 相乗り

    @Test func sameClaimAtTheSameTimeRunsOnce() async throws {
        let f = Fixture(open: false)
        let c = f.coordinator()
        let first = Task { await c.handle(claim()) }
        let second = Task { await c.handle(claim()) }
        try await waitUntil("both requests wait") { c.waitingCountForTesting == 2 && f.started.count == 1 }
        f.open()
        #expect(await first.value == .handedOver)
        #expect(await second.value == .handedOver)
        #expect(f.started == [1])
        #expect(c.inFlightCountForTesting == 0)
    }

    @Test func differentClaimsRunSeparately() async throws {
        let f = Fixture(open: false)
        let c = f.coordinator()
        let first = Task { await c.handle(claim(1)) }
        let second = Task { await c.handle(claim(2)) }
        try await waitUntil("both have started") { f.started.count == 2 }
        f.open()
        #expect(await first.value == .handedOver)
        #expect(await second.value == .handedOver)
        #expect(Set(f.started) == [1, 2])
    }

    // MARK: - 回数

    /// 終わった後の同じ頼みは新しく数える。31 回目は断り、いちばん古い記録が 60 秒を過ぎれば通る。
    @Test func limitsStartsPerMinute() async {
        let f = Fixture()
        let c = f.coordinator()
        for _ in 0..<30 { #expect(await c.handle(claim()) == .handedOver) }
        #expect(await c.handle(claim()) == .tooManyRequests(retryAfter: 60))
        f.time += .milliseconds(10_500)
        #expect(await c.handle(claim()) == .tooManyRequests(retryAfter: 50))
        f.time += .milliseconds(49_499)
        #expect(await c.handle(claim()) == .tooManyRequests(retryAfter: 1))
        #expect(f.started.count == 30)
        f.time += .milliseconds(1)
        #expect(await c.handle(claim()) == .handedOver)
        #expect(f.started.count == 31)
    }

    @Test func refusedAndSharedRequestsAreNotCounted() async throws {
        let f = Fixture(open: false)
        let c = f.coordinator()
        f.restoring = true
        for _ in 0..<40 { #expect(await c.handle(claim()) == .starting) }
        f.restoring = false
        // 1 回だけ始め、残りは相乗りする。
        let shared = (0..<40).map { _ in Task { await c.handle(claim()) } }
        try await waitUntil("every request waits") { c.waitingCountForTesting == 40 }
        f.open()
        for t in shared { #expect(await t.value == .handedOver) }
        #expect(f.started.count == 1)
        for _ in 0..<29 { #expect(await c.handle(claim()) == .handedOver) }
        #expect(await c.handle(claim()) == .tooManyRequests(retryAfter: 60))
        #expect(f.started.count == 30)
    }

    /// 回数がいっぱいでも、処理中の頼みへの相乗りは通る。
    @Test func joiningIsAllowedWhenTheLimitIsReached() async throws {
        let f = Fixture(open: false)
        let c = f.coordinator()
        let running = (1...30).map { id in Task { await c.handle(claim(id)) } }
        try await waitUntil("all have started") { f.started.count == 30 }
        #expect(await c.handle(claim(31)) == .tooManyRequests(retryAfter: 60))
        let joined = Task { await c.handle(claim(1)) }
        try await waitUntil("the request joined") { c.waitingCountForTesting == 31 }
        f.open()
        #expect(await joined.value == .handedOver)
        for t in running { #expect(await t.value == .handedOver) }
        #expect(f.started.count == 30)
    }

    // MARK: - 返事の時間

    @Test func slowReopenRepliesPreparingAndKeepsRunning() async throws {
        let f = Fixture(open: false)
        let c = f.coordinator(replyLimit: .milliseconds(20))
        #expect(await c.handle(claim()) == .preparing)
        #expect(f.finished.isEmpty)
        #expect(c.waitingCountForTesting == 0)
        #expect(c.inFlightCountForTesting == 1)
        // まだ走っている間の同じ頼みは、新しく始めず、届いてから期限まで待つ。
        let begin = ContinuousClock.now
        #expect(await c.handle(claim()) == .preparing)
        #expect(ContinuousClock.now - begin >= .milliseconds(20))
        #expect(f.started == [1])

        f.open()
        try await waitUntil("the record is removed") { c.inFlightCountForTesting == 0 }
        #expect(f.finished == [1])
        #expect(!f.sawCancellation)
        #expect(await c.handle(claim()) == .handedOver)
        #expect(f.started == [1, 1])
    }

    // MARK: - 要求の取り消し

    /// 要求が取り消されても `reopen` は続き、相乗りした要求は結果を受け取る。
    @Test func cancelledRequestDoesNotStopTheReopen() async throws {
        let f = Fixture(open: false)
        let c = f.coordinator()
        let first = Task { await c.handle(claim()) }
        try await waitUntil("the first request waits") { c.waitingCountForTesting == 1 && f.started.count == 1 }
        let second = Task { await c.handle(claim()) }
        try await waitUntil("the second request waits") { c.waitingCountForTesting == 2 }

        first.cancel()
        _ = await first.value   // 門を開ける前に戻る（待ちを残さない）
        #expect(c.waitingCountForTesting == 1)
        #expect(c.inFlightCountForTesting == 1)

        f.open()
        #expect(await second.value == .handedOver)
        #expect(f.finished == [1])
        #expect(!f.sawCancellation)
        #expect(c.inFlightCountForTesting == 0)
    }

    /// 相乗りした側だけが取り消されても、始めた側は結果を受け取る。
    @Test func cancelledJoinerDoesNotAffectTheFirstRequest() async throws {
        let f = Fixture(open: false)
        let c = f.coordinator()
        let first = Task { await c.handle(claim()) }
        try await waitUntil("the first request waits") { c.waitingCountForTesting == 1 && f.started.count == 1 }
        let joiner = Task { await c.handle(claim()) }
        try await waitUntil("the joiner waits") { c.waitingCountForTesting == 2 }

        joiner.cancel()
        #expect(await joiner.value == .preparing)
        #expect(c.waitingCountForTesting == 1)

        f.open()
        #expect(await first.value == .handedOver)
        #expect(f.started == [1])
        #expect(c.inFlightCountForTesting == 0)
    }

    /// すでに取り消された要求も待ちを残さず、始めた `reopen` は最後まで走る。
    @Test func alreadyCancelledRequestLeavesNoWaiter() async throws {
        let f = Fixture(open: false)
        let c = f.coordinator()
        let request = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await c.handle(claim())
        }
        #expect(await request.value == .preparing)
        #expect(c.waitingCountForTesting == 0)
        #expect(c.inFlightCountForTesting == 1)

        f.open()
        try await waitUntil("the record is removed") { c.inFlightCountForTesting == 0 }
        #expect(f.finished == [1])
        #expect(!f.sawCancellation)
    }

    // MARK: - 口のつなぎ

    /// 127.0.0.1 の口は、どちらの形でも道を持つ。
    @Test(arguments: [LocalEndpointMode.full, .viewerTokensOnly])
    func localEndpointHasTheRoute(mode: LocalEndpointMode) {
        let bag = TemporaryDefaultsBag()
        let controller = LocalControlController()
        let config = LocalControlController.makeConfig(port: 12345, mode: mode, viewerRelay: controller.viewerRelay,
                                                       defaults: bag.make("viewer-reopen"))
        #expect(hasReopenRoute(controller.makeCore(config: config)))
    }

    @Test func sharedServerHasNoRoute() {
        let bag = TemporaryDefaultsBag()
        let config = ServerController.makeConfig(defaults: bag.make("viewer-reopen"))
        #expect(config.viewerReopen == nil)
        #expect(!hasReopenRoute(ServerController.shared.makeCore(config: config)))
    }

    /// 券を確かめる鍵は、要求のたびに保存済みの秘密から作る。無ければ作らずに nil のまま。
    @Test func signerFollowsTheStoredSecret() throws {
        let bag = TemporaryDefaultsBag()
        let defaults = bag.make("viewer-reopen")
        let controller = LocalControlController()
        let endpoint = try #require(LocalControlController.makeConfig(
            port: 12345, mode: .viewerTokensOnly, viewerRelay: controller.viewerRelay, defaults: defaults).viewerReopen)
        #expect(endpoint.signer() == nil)
        #expect(ServerPreferences.viewerReopenSecretIfPresent(defaults: defaults) == nil)

        let secret = ServerPreferences.ensureViewerReopenSecret(defaults: defaults)
        let ticket = try #require(ViewerReopenTicketSigner(secret: secret).ticket(for: claim()))
        #expect(endpoint.signer()?.claim(from: ticket) == claim())
        ServerPreferences.regenerateViewerReopenSecret(defaults: defaults)
        #expect(endpoint.signer() != nil)
        #expect(endpoint.signer()?.claim(from: ticket) == nil)
    }

    /// 口の組み立てから道・券の確かめ・まとめ役までつながっている（口は開かず、要求を直に渡す）。
    /// まとめ役はこの Mac の設定を読むだけなので、設定がオフなら `disabled`、オンなら `libraryNotOpen` になる。
    @Test func requestsReachTheCoordinatorThroughTheLocalEndpoint() async throws {
        let bag = TemporaryDefaultsBag()
        let defaults = bag.make("viewer-reopen")
        let controller = LocalControlController()
        let config = LocalControlController.makeConfig(
            port: 12345, mode: .viewerTokensOnly, viewerRelay: controller.viewerRelay, defaults: defaults)
        let responder = controller.makeCore(config: config).buildRouter().buildResponder()
        let unknown = ViewerReopenClaim(libraryUUID: UUID().uuidString, bookID: 1, bookStamp: "added:1",
                                        viewerBundleIdentifier: "com.example.viewer")
        let secret = ServerPreferences.ensureViewerReopenSecret(defaults: defaults)
        let ticket = try #require(ViewerReopenTicketSigner(secret: secret).ticket(for: unknown))
        let otherSecret = ServerPreferences.ensureViewerReopenSecret(defaults: bag.make("viewer-reopen-other"))
        let otherTicket = try #require(ViewerReopenTicketSigner(secret: otherSecret).ticket(for: unknown))

        func send(_ ticket: String, origin: String? = nil) async throws -> (status: Int, body: String) {
            var headers: HTTPFields = [.authorization: "Bearer \(ticket)", .contentType: "application/json"]
            if let origin { headers[.origin] = origin }
            let request = Request(
                head: HTTPRequest(method: .post, scheme: "http", authority: "127.0.0.1:12345",
                                  path: "/api/v1/viewer/reopen", headerFields: headers),
                body: RequestBody(buffer: ByteBuffer(string: #"{"version":1}"#)))
            let context = LibraryRequestContext(
                source: .init(channel: NIOAsyncTestingChannel(), logger: Logger(label: "viewer-reopen-test")))
            do {
                let response = try await responder.respond(to: request, context: context)
                let writer = CollectingBodyWriter()
                try await response.body.write(writer)
                return (response.status.code, writer.text)
            } catch let error as HTTPError {
                // Refusals without a body are thrown; the application turns them into responses.
                return (error.status.code, error.body ?? "")
            }
        }

        let accepted = try await send(ticket)
        let reachedTheCoordinator = (accepted.status == 403 && accepted.body == #"{"reason":"disabled"}"#)
            || (accepted.status == 409 && accepted.body == #"{"reason":"libraryNotOpen"}"#)
        #expect(reachedTheCoordinator, "\(accepted.status) \(accepted.body)")

        let refused = try await send(otherTicket)
        #expect(refused.status == 401)
        #expect(refused.body == #"{"reason":"invalidTicket"}"#)

        let fromBrowser = try await send(ticket, origin: "http://127.0.0.1:12345")
        #expect(fromBrowser.status == 403)
        #expect(fromBrowser.body.isEmpty)
    }

    /// 応答の本文を文字列に集める。
    private final class CollectingBodyWriter: ResponseBodyWriter {
        private(set) var text = ""
        func write(_ buffer: ByteBuffer) async throws { text += String(buffer: buffer) }
        func finish(_ trailingHeaders: HTTPFields?) async throws {}
    }

    /// 開き直しの入口は 127.0.0.1 の口だけで、アプリは URL スキームを登録しない。
    @Test func noURLSchemeIsRegistered() {
        #expect(Bundle.main.bundleIdentifier == "app.shelfsmith.stacknest", "アプリの Info.plist を見ている")
        #expect(Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") == nil)
    }

    private func hasReopenRoute(_ core: LibraryServerCore) -> Bool {
        core.buildRouter().routes.contains { $0.method == .post && $0.path.description == "/api/v1/viewer/reopen" }
    }
}
