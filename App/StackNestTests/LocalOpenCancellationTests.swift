// SPDX-License-Identifier: MIT
import Testing
import Foundation
import AppCore
import EPUBAdapter
import LibraryStore
import RemoteClient
import StackroomFormat
@testable import StackNest

/// G74 Task 4: 試験用の「入った」印（偽物の await に入ったかを `waitUntil` で待つ）。
final class G74Entered: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool { lock.withLock { stored } }
    func mark() { lock.withLock { stored = true } }
}

/// G74 Task 4: 待ち方を選べる偽物の振る舞い。`hold…` は取り消されるまで待つ（固定の sleep ではない）。
enum G74FakeStep: Sendable {
    /// 取り消されるまで待ち、`CancellationError` を投げる。
    case holdThenThrowCancellation
    /// 取り消されるまで待ち、その後で値を返す（取り消しに気づかない読み手の遅い成功）。
    case holdThenSucceed
    /// すぐに投げる。
    case fail(any Error & Sendable)
    /// すぐに成功する。
    case succeed
}

/// 取り消されるまで待つ。`Task.sleep` は取り消しで投げるので、ここでは握りつぶして戻る。
private func g74HoldUntilCancelled(_ entered: G74Entered) async {
    entered.mark()
    while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(600))
    }
}

struct G74FakeImageBook: EPUBImageBookReading {
    var pageCount: Int { 3 }
    var readingDirection: EPUBReadingDirection { .rtl }
    var spreads: [EPUBPageSpread] { [] }
    func imageData(at index: Int) async throws -> Data { Data() }
}

/// `openImageBook` だけを使う偽物の EPUB の読み手。
struct G74FakeEPUBReader: EPUBReading {
    let step: G74FakeStep
    /// `.succeed`・`.holdThenSucceed` で handle を返すか（false なら nil＝画像本ではない）。
    var returnsImageBook = true
    let entered = G74Entered()

    func open(url: URL) async throws -> EPUBBookInfo { throw EPUBAdapterError.cannotOpen("unused") }
    func coverImageData(url: URL, maxPixelSize: Int) async throws -> Data? { nil }
    func openImageBook(url: URL) async throws -> (any EPUBImageBookReading)? {
        switch step {
        case .holdThenThrowCancellation:
            await g74HoldUntilCancelled(entered)
            throw CancellationError()
        case .holdThenSucceed:
            await g74HoldUntilCancelled(entered)
        case .fail(let error):
            entered.mark()
            throw error
        case .succeed:
            entered.mark()
        }
        return returnsImageBook ? G74FakeImageBook() : nil
    }
}

/// ページ数の読み方を選べる偽物の本の中身。
struct G74FakeContent: BookContent {
    let step: G74FakeStep
    var pages = 3
    let entered = G74Entered()

    var pageCount: Int {
        get async throws {
            switch step {
            case .holdThenThrowCancellation:
                await g74HoldUntilCancelled(entered)
                throw CancellationError()
            case .holdThenSucceed:
                await g74HoldUntilCancelled(entered)
            case .fail(let error):
                entered.mark()
                throw error
            case .succeed:
                entered.mark()
            }
            return pages
        }
    }
    func imageData(at page: Int) async throws -> Data { Data() }
}

/// G74 Task 4: ローカル（`AppState`）とオフライン（`OfflineLibraryView`）で内蔵ビューアを開く途中の取り消し。
/// 取り消しなら外部ビューアへも EPUB の窓へも逃がさず・窓を出さず・「開き中」の登録を外す。本当の失敗は今までどおり。
///
/// `HelperLauncher.launch` は差し替えない（差し替える試験は `ExternalViewerSyncWiringTests` の直列の Suite に置く）。
/// 外部ビューアは設定しないので、逃がしてしまっても何も起動しない。外部ビューアへ逃がしたかは
/// `openInExternalViewer` が最初に呼ぶ `viewerHandoff.recordLastRead` で数える。
/// 窓を出す（`controller.present()`）経路には届かない入力だけを使う（遅い成功は判定の補助 `BuiltInOpenSteps` で試す）。
@MainActor
@Suite("G74: ローカル・オフラインを開く途中の取り消し", .serialized)
struct LocalOpenCancellationTests {
    final class Handoffs { var lastReads = 0 }

    struct Env {
        let temp: TemporaryDefaults
        let base: URL
        let state: AppState
        let book: BookRow
        let identity: ViewerIdentity
        let handoffs: Handoffs
        @MainActor func cleanup() {
            ViewerWindowRegistry.shared.cancelOpen(identity)
            temp.remove()
            try? FileManager.default.removeItem(at: base)
        }
    }

    /// 外部ビューアを設定していないローカルの書庫と、そこにある 1 冊（`path` の実体は作らない）。
    func makeEnv(path: String) throws -> Env {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("g74-local-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let db = try Database.openInMemory()
        try db.migrate()
        try db.insertBook(BookRecord(
            id: 1, title: "本の題名", author: nil, genre: nil,
            path: base.appendingPathComponent(path).path, dateAdded: Date(timeIntervalSince1970: 100), playDate: nil,
            bookType: 0, fileType: 2, pages: 3, myRate: 0, unseen: true,
            keywordA: nil, keywordB: nil, keywordC: nil, neta: nil))
        let temp = TemporaryDefaults("g74-local")
        let settings = ViewerSettings(defaults: temp.defaults)
        let handoffs = Handoffs()
        let state = AppState(bundleURL: base.appendingPathComponent("g74.stacknest"))
        state.database = db
        state.librarySettings = try LibrarySettings(database: db)
        state.viewerSettings = settings
        state.viewerHandoff = ExternalViewerHandoff(
            tokens: ViewerTokenStore(defaults: temp.defaults),
            references: BookReferenceStore(baseDirectory: base.appendingPathComponent("AppSupport")),
            localPort: { 4321 },
            isLocalEndpointRunning: { false },
            recordLastRead: { _ in handoffs.lastReads += 1 },
            now: { Date() },
            relays: ViewerRelayRegistry(),
            relaysRemoteBooks: false,
            sleep: { _ in throw CancellationError() },
            useRecheckInterval: .seconds(5),
            useRecheckLimit: .zero,
            confirmedViewers: ConfirmedViewerStore(defaults: temp.defaults),
            startRelayPrefetch: { _, _ in })
        let book = try #require(try db.fetchBook(id: 1))
        let identity = ViewerIdentity.local(bundlePath: state.bundleURL.path, bookID: book.id)
        return Env(temp: temp, base: base, state: state, book: book, identity: identity, handoffs: handoffs)
    }

    func options(_ env: Env) -> ViewerOptions {
        ViewerOptions(pageDirection: env.state.viewerSettings.pageDirection,
                      endOfBookBehavior: env.state.viewerSettings.endOfBookBehavior)
    }

    // MARK: - ローカル: ページ数を読む途中（presentBuiltInViewer）

    @Test("ページ数を読む途中で取り消すと、外部ビューアへ逃がさず、エラーも出さず、もう一度開ける")
    func cancelWhileReadingPageCountStaysQuiet() async throws {
        let env = try makeEnv(path: "folder-book"); defer { env.cleanup() }
        let content = G74FakeContent(step: .holdThenThrowCancellation)
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        let opts = options(env)
        let task = Task { @MainActor in
            await env.state.runBuiltInViewerOpen(env.book, content: content, identity: env.identity,
                                                 options: opts, resumeDirect: false)
        }
        try await waitUntil { content.entered.value }
        task.cancel()
        await task.value

        #expect(env.handoffs.lastReads == 0, "取り消しで外部ビューアへ逃がさない")
        #expect(env.state.error == nil)
        #expect(ViewerWindowRegistry.shared.frontIfPresent(env.identity) == false, "窓も開き中の登録も残らない")
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity), "取り消した後に同じ本をもう一度開ける")
    }

    @Test("ページ数を読めない本（取り消しではない）は今までどおり外部ビューアへ逃がす")
    func pageCountFailureStillFallsBackToExternal() async throws {
        let env = try makeEnv(path: "folder-book"); defer { env.cleanup() }
        let content = G74FakeContent(step: .fail(BookContentError.invalidPath("broken")))
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        await env.state.runBuiltInViewerOpen(env.book, content: content, identity: env.identity,
                                             options: options(env), resumeDirect: false)

        #expect(env.handoffs.lastReads == 1, "外部ビューアへ逃がす")
        #expect(env.state.error != nil, "外部ビューアが無い（ファイルも無い）ので失敗を出す")
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity), "開き中の登録は外れている")
    }

    // MARK: - ローカル: 画像本 EPUB の判定の途中（openInBuiltInViewer）

    @Test("画像本 EPUB の判定の途中で取り消すと、EPUB の窓へも外部ビューアへも逃がさず、もう一度開ける")
    func cancelWhileProbingImageEPUBStaysQuiet() async throws {
        let env = try makeEnv(path: "missing.epub"); defer { env.cleanup() }
        let reader = G74FakeEPUBReader(step: .holdThenThrowCancellation)
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        let path = try #require(env.book.path)
        let task = Task { @MainActor in
            await env.state.runLocalImageEPUBOpen(env.book, reader: reader, path: path,
                                                  identity: env.identity, resumeDirect: false)
        }
        try await waitUntil { reader.entered.value }
        task.cancel()
        await task.value

        // EPUB の窓へ回すと、その場で `beginOpen` し直すか（描き手があるとき）、外部ビューアへ逃がす（無いとき）。
        #expect(env.handoffs.lastReads == 0, "取り消しで外部ビューアへ逃がさない")
        #expect(env.state.error == nil)
        #expect(ViewerWindowRegistry.shared.frontIfPresent(env.identity) == false, "EPUB の窓の開き中も残らない")
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity), "取り消した後に同じ本をもう一度開ける")
    }

    @Test("画像本 EPUB の判定に失敗（取り消しではない）したら今までどおり EPUB の窓へ回す（開けなければ外部へ）")
    func probeFailureStillFallsBackToTheEPUBReader() async throws {
        let env = try makeEnv(path: "missing.epub"); defer { env.cleanup() }
        let reader = G74FakeEPUBReader(step: .fail(EPUBAdapterError.cannotOpen("broken")))
        #expect(ViewerWindowRegistry.shared.beginOpen(env.identity))
        let path = try #require(env.book.path)
        await env.state.runLocalImageEPUBOpen(env.book, reader: reader, path: path,
                                              identity: env.identity, resumeDirect: false)

        // ファイルが無いので EPUB の窓も作れず、最後は外部ビューアへ（外部ビューアも未設定なので何も起動しない）。
        try await waitUntil { env.handoffs.lastReads == 1 }
        #expect(env.state.error != nil)
    }

    // MARK: - 判定の補助（オフラインもこれを使う）: openImageBook の結果

    @Test("openImageBook の途中で取り消すと .cancelled（今までの try? では nil＝テキストの EPUB として窓を作りに行っていた）")
    func probeCancelledWhileHeld() async throws {
        let reader = G74FakeEPUBReader(step: .holdThenThrowCancellation)
        let task = Task { await BuiltInOpenSteps.probeImageBook(reader: reader, url: URL(fileURLWithPath: "/x.epub")) }
        try await waitUntil { reader.entered.value }
        task.cancel()
        guard case .cancelled = await task.value else { Issue.record("expected .cancelled"); return }
    }

    @Test("openImageBook が取り消しの形の失敗（URLError・RemoteClientError）を投げたら .cancelled")
    func probeCancellationShapedErrors() async {
        for error: any Error & Sendable in [URLError(.cancelled), RemoteClientError.cancelled] {
            let reader = G74FakeEPUBReader(step: .fail(error))
            guard case .cancelled = await BuiltInOpenSteps.probeImageBook(reader: reader, url: URL(fileURLWithPath: "/x.epub")) else {
                Issue.record("expected .cancelled for \(error)"); continue
            }
        }
    }

    @Test("取り消された後で handle が返っても .cancelled（後から窓を開かない）")
    func probeLateSuccessAfterCancelIsCancelled() async throws {
        let reader = G74FakeEPUBReader(step: .holdThenSucceed)
        let task = Task { await BuiltInOpenSteps.probeImageBook(reader: reader, url: URL(fileURLWithPath: "/x.epub")) }
        try await waitUntil { reader.entered.value }
        task.cancel()
        guard case .cancelled = await task.value else { Issue.record("expected .cancelled"); return }
    }

    @Test("取り消しでなければ今までどおり: 画像本・画像本ではない・失敗")
    func probePairs() async {
        let url = URL(fileURLWithPath: "/x.epub")
        guard case .imageBook = await BuiltInOpenSteps.probeImageBook(
            reader: G74FakeEPUBReader(step: .succeed), url: url) else { Issue.record("expected .imageBook"); return }
        guard case .notImageBook = await BuiltInOpenSteps.probeImageBook(
            reader: G74FakeEPUBReader(step: .succeed, returnsImageBook: false), url: url) else {
            Issue.record("expected .notImageBook"); return
        }
        guard case .failed = await BuiltInOpenSteps.probeImageBook(
            reader: G74FakeEPUBReader(step: .fail(EPUBAdapterError.cannotOpen("broken"))), url: url) else {
            Issue.record("expected .failed"); return
        }
    }

    // MARK: - 判定の補助（オフラインもこれを使う）: ページ数

    @Test("ページ数を読む途中で取り消すと .cancelled")
    func pageCountCancelledWhileHeld() async throws {
        let content = G74FakeContent(step: .holdThenThrowCancellation)
        let task = Task { await BuiltInOpenSteps.checkPageCount(of: content) }
        try await waitUntil { content.entered.value }
        task.cancel()
        guard case .cancelled = await task.value else { Issue.record("expected .cancelled"); return }
    }

    @Test("ページ数が取り消しの形の失敗を投げたら .cancelled")
    func pageCountCancellationShapedErrors() async {
        for error: any Error & Sendable in [URLError(.cancelled), RemoteClientError.cancelled, CancellationError()] {
            guard case .cancelled = await BuiltInOpenSteps.checkPageCount(of: G74FakeContent(step: .fail(error))) else {
                Issue.record("expected .cancelled for \(error)"); continue
            }
        }
    }

    @Test("取り消された後でページ数が返っても .cancelled（後から窓を開かない）")
    func pageCountLateSuccessAfterCancelIsCancelled() async throws {
        let content = G74FakeContent(step: .holdThenSucceed)
        let task = Task { await BuiltInOpenSteps.checkPageCount(of: content) }
        try await waitUntil { content.entered.value }
        task.cancel()
        guard case .cancelled = await task.value else { Issue.record("expected .cancelled"); return }
    }

    @Test("取り消しでなければ今までどおり: 読めた・0 ページ・読めない")
    func pageCountPairs() async {
        guard case .ready(let count, let note) = await BuiltInOpenSteps.checkPageCount(
            of: G74FakeContent(step: .succeed)) else { Issue.record("expected .ready"); return }
        #expect(count == 3)
        #expect(note == nil)
        guard case .noPages = await BuiltInOpenSteps.checkPageCount(
            of: G74FakeContent(step: .succeed, pages: 0)) else { Issue.record("expected .noPages"); return }
        guard case .threw = await BuiltInOpenSteps.checkPageCount(
            of: G74FakeContent(step: .fail(BookContentError.invalidPath("broken")))) else {
            Issue.record("expected .threw"); return
        }
    }
}
