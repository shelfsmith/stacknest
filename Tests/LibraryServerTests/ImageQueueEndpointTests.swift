// SPDX-License-Identifier: MIT
import AppCore
import CoreGraphics
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import ImageIO
import LibraryServerAPI
import Logging
import NIOEmbedded
import StackNestTestSupport
import Testing
@testable import LibraryServer

/// 本を開く・取り出す・縮小する要求は、画像の順番待ちを通る。枠は試験の側で握り、実時間では待たない。
@Suite("Page and cover work waits its turn", .timeLimit(.minutes(1)))
struct ImageQueueEndpointTests {
    private static let lane = "images"
    private static let entryName = "p1.png"

    private func makeControl(maxWait: Duration, openBooks: Int? = nil) -> RequestLoadControl {
        var limits = RequestLimits()
        limits.maxWait = maxWait
        limits.imageWorkers = 1
        if let openBooks { limits.openBooks = openBooks }
        return RequestLoadControl(limits: limits)
    }

    private func makeCore(_ lib: ServedLibrary, _ control: RequestLoadControl,
                          transcoder: any ImageTranscoding = PassthroughTranscoder()) -> LibraryServerCore {
        LibraryServerCore(config: .init(port: 0, token: "R", editToken: "W", transcoder: transcoder),
                          dataSource: StaticLibraryDataSource(libraries: [lib]), loadControl: control)
    }

    /// 画像の枠を握ったまま `body` を走らせる。
    private func holdingSlot<T: Sendable>(_ control: RequestLoadControl,
                                          _ body: (_ release: @Sendable () async -> Void) async throws -> T) async throws -> T {
        let held = AsyncGate()
        let released = AsyncGate()
        let holder = Task {
            try await control.images.withSlot(lane: Self.lane, principal: "holder", deadline: .now) {
                await held.open()
                await released.wait()
            }
        }
        await held.wait()
        do {
            let value = try await body { await released.open() }
            await released.open()
            try await holder.value
            return value
        } catch {
            await released.open()
            _ = try? await holder.value
            throw error
        }
    }

    private struct NeverQueued: Error { let expected: Int }

    /// 待ちが `count` 件になるまで順番を譲る。ならなければ固まらずに失敗する。
    private func waitForWaiters(_ count: Int, _ control: RequestLoadControl) async throws {
        for _ in 0..<2_000_000 {
            if await control.images.waitingCount(lane: Self.lane) == count { return }
            await Task.yield()
        }
        throw NeverQueued(expected: count)
    }

    private struct Call: Sendable {
        var path: String
        var method: HTTPRequest.Method = .get
        var token = "R"
        var json: String?
        var image: Data?
        var ifNoneMatch: String?
    }

    private func execute(_ client: some TestClientProtocol, _ lib: ServedLibrary, _ call: Call) async throws -> TestResponse {
        var headers: HTTPFields = [.authorization: "Bearer \(call.token)", .acceptLanguage: "en"]
        var body: ByteBuffer?
        if let json = call.json {
            headers[.contentType] = "application/json"
            body = ByteBuffer(string: json)
        } else if let image = call.image {
            headers[.contentType] = "application/octet-stream"
            body = ByteBuffer(bytes: image)
        }
        if let tag = call.ifNoneMatch { headers[.ifNoneMatch] = tag }
        return try await client.execute(uri: "/api/v1/libraries/\(lib.uuid)/\(call.path)", method: call.method,
                                        headers: headers, body: body) { $0 }
    }

    private func putCover(_ id: Int) throws -> Call {
        Call(path: "books/\(id)/cover-image", method: .put, token: "W",
             image: try CoverSpecimen.jpeg(width: 32, height: 32))
    }

    private func progress(_ id: Int, _ page: Int) -> Call {
        Call(path: "books/\(id)/progress", method: .post, json: #"{"page": \#(page)}"#)
    }

    /// 順番待ちに並ぶ要求の全部。`progress` は、保存済みの位置が 0 より先のとき。
    private func queuedCalls(_ id: Int) throws -> [Call] {
        [
            Call(path: "books/\(id)/manifest"),
            Call(path: "books/\(id)/pages/0"),
            Call(path: "books/\(id)/cover?maxw=50"),
            Call(path: "books/\(id)/entry-image?name=\(Self.entryName)"),
            Call(path: "books/\(id)/cover-candidates"),
            Call(path: "books/\(id)/page-layout", method: .post, token: "W", json: #"{"page": 1, "mode": 1}"#),
            progress(id, 0),
            try putCover(id),
        ]
    }

    private func expectBusy(_ response: TestResponse, _ path: String) throws {
        #expect(response.status == .serviceUnavailable, "\(path)")
        #expect(response.headers[.retryAfter] == "2", "\(path)")
        let body = try? JSONDecoder().decode(SearchQueryErrorBody.self, from: Data(buffer: response.body))
        #expect(body?.error.code == "busy", "\(path)")
    }

    private func thumbnail(_ lib: ServedLibrary, _ id: Int) -> URL { coverURL(bundleURL: lib.bundleURL, bookID: id) }

    /// 3 ページの本。表紙があり、2 ページ目まで読んである。
    private func makeBook(_ fx: TestLibraryFixture) throws -> Int {
        let id = try fx.addRealBook(zipFixtureNamed: "three_pages")
        try fx.addLargeCover(bookID: id)
        try fx.db.updateLastPage(bookID: id, lastPage: 2)
        return id
    }

    @Test func imageRoutesAnswerBusy() async throws {
        let fx = try TestLibraryFixture(name: "IQ-BUSY", bookCount: 0); defer { fx.cleanup() }
        let id = try makeBook(fx)
        let lib = fx.servedLibrary()
        let control = makeControl(maxWait: .zero)
        let cover = try Data(contentsOf: thumbnail(lib, id))
        try await makeCore(lib, control).buildApplication().test(.router) { client in
            try await holdingSlot(control) { _ in
                for call in try queuedCalls(id) {
                    try expectBusy(try await execute(client, lib, call), call.path)
                }
            }
            // A refused write leaves everything as it was.
            #expect(try Data(contentsOf: thumbnail(lib, id)) == cover)
            #expect(try fx.db.fetchBook(id: id)?.coverImageName == nil)
            #expect(try fx.db.loadViewerState(bookID: id).overrides.isEmpty)
            // Once the slot is free the same requests go through, even with no time to wait.
            for call in try queuedCalls(id) {
                let response = try await execute(client, lib, call)
                #expect(response.status == .ok, "\(call.path)")
            }
        }
        #expect(await control.images.lanes.isEmpty)
    }

    @Test func routesOutsideTheQueue() async throws {
        let fx = try TestLibraryFixture(name: "IQ-OUTSIDE", bookCount: 0); defer { fx.cleanup() }
        let id = try makeBook(fx)
        let lib = fx.servedLibrary()
        let control = makeControl(maxWait: .zero)
        try await makeCore(lib, control).buildApplication().test(.router) { client in
            var revalidations: [Call] = []
            for path in ["books/\(id)/cover?maxw=50", "books/\(id)/entry-image?name=\(Self.entryName)&maxw=50"] {
                let etag = try #require(try await execute(client, lib, Call(path: path)).headers[.eTag])
                revalidations.append(Call(path: path, ifNoneMatch: etag))
            }
            try await holdingSlot(control) { _ in
                let cover = try await execute(client, lib, Call(path: "books/\(id)/cover"))
                #expect(cover.status == .ok)
                for call in revalidations {
                    let response = try await execute(client, lib, call)
                    #expect(response.status == .notModified, "\(call.path)")
                }
                for json in [#"{"page": 2}"#, #"{"page": 0, "restart": true}"#] {
                    let response = try await execute(client, lib, Call(path: "books/\(id)/progress", method: .post, json: json))
                    #expect(response.status == .ok, "\(json)")
                }
            }
        }
        #expect(try fx.db.loadViewerState(bookID: id).lastPage == 0)
    }

    @Test func busyProgressDoesNotMoveThePosition() async throws {
        let fx = try TestLibraryFixture(name: "IQ-PROGRESS", bookCount: 0); defer { fx.cleanup() }
        let id = try makeBook(fx)
        try fx.db.setUnread(bookIDs: [id], unread: true)
        let before = try fx.db.fetchBook(id: id)
        let lib = fx.servedLibrary()
        let control = makeControl(maxWait: .zero)
        try await makeCore(lib, control).buildApplication().test(.router) { client in
            try await holdingSlot(control) { _ in
                try expectBusy(try await execute(client, lib, progress(id, 0)), "progress")
            }
        }
        #expect(try fx.db.loadViewerState(bookID: id).lastPage == 2)
        let after = try fx.db.fetchBook(id: id)
        #expect(after?.unseen == true)
        #expect(after?.playDate == before?.playDate)
    }

    /// 要求が届いた時刻を選んで、経路に直接渡す。
    private func respond(_ core: LibraryServerCore, _ lib: ServedLibrary, _ call: Call,
                         receivedAt: ContinuousClock.Instant) async throws -> HTTPResponse.Status {
        var context = LibraryRequestContext(source: .init(channel: NIOAsyncTestingChannel(), logger: Logger(label: "image-queue")))
        context.receivedAt = receivedAt
        let head = HTTPRequest(method: call.method, scheme: "http", authority: "localhost",
                               path: "/api/v1/libraries/\(lib.uuid)/\(call.path)",
                               headerFields: [.authorization: "Bearer \(call.token)"])
        let request = Request(head: head, body: .init(buffer: ByteBuffer(bytes: call.image ?? Data())))
        return try await core.buildRouter().buildResponder().respond(to: request, context: context).status
    }

    @Test func slowUploadIsNotCountedAsWaiting() async throws {
        let fx = try TestLibraryFixture(name: "IQ-UPLOAD", bookCount: 0); defer { fx.cleanup() }
        let id = try makeBook(fx)
        let lib = fx.servedLibrary()
        let control = makeControl(maxWait: .seconds(3600))
        let core = makeCore(lib, control)
        let longAgo = ContinuousClock.now.advanced(by: .seconds(-7200))
        let upload = try putCover(id)
        try await holdingSlot(control) { release in
            // The other routes count from the arrival of the request.
            let page = try await respond(core, lib, Call(path: "books/\(id)/pages/0"), receivedAt: longAgo)
            #expect(page == .serviceUnavailable)

            let waiting = Task { try await respond(core, lib, upload, receivedAt: longAgo) }
            try await waitForWaiters(1, control)
            // An expired wait would leave the queue on its own.
            for _ in 0..<1_000 { await Task.yield() }
            #expect(await control.images.waitingCount(lane: Self.lane) == 1)
            await release()
            let status = try await waiting.value
            #expect(status == .ok)
        }
    }

    /// 縮小は枠の中で走る（縮小している間、枠は埋まっている）。
    @Test func scalingHoldsTheSlot() async throws {
        final class BlockingTranscoder: ImageTranscoding {
            let (started, reached) = AsyncStream.makeStream(of: Void.self)
            let finish = DispatchSemaphore(value: 0)
            var supportsScaling: Bool { true }
            func scaled(_ data: Data, maxWidth: Int) -> Data {
                reached.yield()
                finish.wait()
                return data
            }
        }
        let fx = try TestLibraryFixture(name: "IQ-SCALE", bookCount: 0); defer { fx.cleanup() }
        let id = try makeBook(fx)
        let lib = fx.servedLibrary()
        for path in ["books/\(id)/pages/0?maxw=50", "books/\(id)/cover?maxw=50",
                     "books/\(id)/entry-image?name=\(Self.entryName)&maxw=50"] {
            let control = makeControl(maxWait: .zero)
            let transcoder = BlockingTranscoder()
            try await withTaskExecutorPreference(OwnThreads()) {
                try await makeCore(lib, control, transcoder: transcoder).buildApplication().test(.router) { client in
                    async let scaled = execute(client, lib, Call(path: path))
                    for await _ in transcoder.started { break }
                    #expect(await control.images.lanes[Self.lane]?.running == 1, "\(path)")
                    transcoder.finish.signal()
                    let response = try await scaled
                    #expect(response.status == .ok, "\(path)")
                }
            }
        }
    }

    /// `call` を 1 本流し、本に触る所で止まるたびに枠が埋まっていることを確かめて、止まった所を順に返す。
    private func stopsInsideTheSlot(_ name: String, _ call: (Int) -> Call) async throws -> [StoppingContent.Point] {
        let fx = try TestLibraryFixture(name: name, bookCount: 0); defer { fx.cleanup() }
        let id = try makeBook(fx)
        let lib = fx.servedLibrary()
        let control = makeControl(maxWait: .zero)
        let (stops, reached) = AsyncStream.makeStream(of: StoppingContent.Stop.self)
        var config = LibraryServerConfig(port: 0, token: "R", editToken: "W")
        config.makeContent = { _, _ in StoppingContent(opening: reached) }
        let core = LibraryServerCore(config: config, dataSource: StaticLibraryDataSource(libraries: [lib]), loadControl: control)
        let request = call(id)
        return try await withTaskExecutorPreference(OwnThreads()) {
            try await core.buildApplication().test(.router) { client in
                async let response = {
                    defer { reached.finish() }
                    return try await execute(client, lib, request)
                }()
                var points: [StoppingContent.Point] = []
                for await stop in stops {
                    #expect(await control.images.lanes[Self.lane]?.running == 1, "\(stop.point)")
                    points.append(stop.point)
                    stop.resume()
                }
                let status = try await response.status
                #expect(status == .ok)
                return points
            }
        }
    }

    @Test func manifestReadsTheBookInsideTheSlot() async throws {
        let points = try await stopsInsideTheSlot("IQ-STOP-MANIFEST") { Call(path: "books/\($0)/manifest?pageNames=1") }
        #expect(points == [.open, .pageCount, .pageNames, .damageNote])
    }

    @Test func pageReadsTheBookInsideTheSlot() async throws {
        let points = try await stopsInsideTheSlot("IQ-STOP-PAGE") { Call(path: "books/\($0)/pages/0") }
        #expect(points == [.open, .imageData])
    }

    @Test func progressReadsTheBookInsideTheSlot() async throws {
        let points = try await stopsInsideTheSlot("IQ-STOP-PROGRESS") { progress($0, 0) }
        #expect(points == [.open, .damageNote])
    }

    @Test func pageLayoutReadsTheBookInsideTheSlot() async throws {
        let points = try await stopsInsideTheSlot("IQ-STOP-LAYOUT") {
            Call(path: "books/\($0)/page-layout", method: .post, token: "W", json: #"{"page": 1, "mode": 1}"#)
        }
        #expect(points == [.open, .pageCount])
    }

    /// 上限で手放された本も、次のページを頼めば開き直す。
    @Test func releasedBookIsReopenedForTheNextPage() async throws {
        let fx = try TestLibraryFixture(name: "IQ-REOPEN", bookCount: 0); defer { fx.cleanup() }
        let first = try fx.addRealBook(zipFixtureNamed: "three_pages")
        let second = try fx.addRealBook(zipFixtureNamed: "two_pages")
        let lib = fx.servedLibrary()
        let core = makeCore(lib, makeControl(maxWait: .seconds(3600), openBooks: 1))
        try await core.buildApplication().test(.router) { client in
            for path in ["books/\(first)/pages/0", "books/\(second)/pages/0", "books/\(first)/pages/1"] {
                let response = try await execute(client, lib, Call(path: path))
                #expect(response.status == .ok, "\(path)")
                #expect(response.body.readableBytes > 0, "\(path)")
            }
        }
    }

    // MARK: - 待つ間の変化

    /// 枠が埋まっている間に要求を並べ、待つ間に `change` を起こしてから枠を放したときの応答（要求の順）。
    private func responsesAfterWaiting(_ core: LibraryServerCore, _ control: RequestLoadControl, _ lib: ServedLibrary,
                                       _ calls: [Call], change: @Sendable () throws -> Void) async throws -> [TestResponse] {
        try await core.buildApplication().test(.router) { client in
            try await holdingSlot(control) { release in
                try await withThrowingTaskGroup(of: (Int, TestResponse).self) { group in
                    for (index, call) in calls.enumerated() {
                        group.addTask { (index, try await execute(client, lib, call)) }
                    }
                    try await waitForWaiters(calls.count, control)
                    try change()
                    await release()
                    return try await group.reduce(into: []) { $0.append($1) }.sorted { $0.0 < $1.0 }.map(\.1)
                }
            }
        }
    }

    @Test func libraryClosedWhileWaitingAnswers503() async throws {
        let fx = try TestLibraryFixture(name: "IQ-CLOSED", bookCount: 0); defer { fx.cleanup() }
        let id = try makeBook(fx)
        let lib = fx.servedLibrary()
        let cover = try Data(contentsOf: thumbnail(lib, id))
        let control = makeControl(maxWait: .seconds(3600))
        let calls = try queuedCalls(id)
        let responses = try await responsesAfterWaiting(makeCore(lib, control), control, lib, calls) { fx.db.close() }
        for (call, response) in zip(calls, responses) {
            #expect(response.status == .serviceUnavailable, "\(call.path)")
            // The library is gone, not busy: no code and no Retry-After.
            #expect(response.headers[.retryAfter] == nil && response.body.readableBytes == 0, "\(call.path)")
        }
        #expect(try Data(contentsOf: thumbnail(lib, id)) == cover)
    }

    @Test func libraryLockedWhileWaitingAnswers403() async throws {
        let fx = try TestLibraryFixture(name: "IQ-LOCKED", bookCount: 0); defer { fx.cleanup() }
        let id = try makeBook(fx)
        let lib = fx.servedLibrary()
        let cover = try Data(contentsOf: thumbnail(lib, id))
        let control = makeControl(maxWait: .seconds(3600))
        let calls = try queuedCalls(id)
        let responses = try await responsesAfterWaiting(makeCore(lib, control), control, lib, calls) {
            try fx.db.setLibrarySetting(key: "lock_password_hash", value: "locked-while-waiting")
        }
        for (call, response) in zip(calls, responses) {
            #expect(response.status == .forbidden, "\(call.path)")
            #expect(response.headers[.init("X-Library-Locked")!] == "1", "\(call.path)")
        }
        #expect(try Data(contentsOf: thumbnail(lib, id)) == cover)
        #expect(try fx.db.fetchBook(id: id)?.coverImageName == nil)
        let state = try fx.db.loadViewerState(bookID: id)
        #expect(state.lastPage == 2)
        #expect(state.overrides.isEmpty)
    }

    @Test func libraryUnservedWhileWaitingAnswers404() async throws {
        struct Source: LibraryServerDataSource {
            let libraries: LockedValue<[ServedLibrary]>
            func servedLibraries() async -> [ServedLibrary] { libraries.value }
        }
        let fx = try TestLibraryFixture(name: "IQ-UNSERVED", bookCount: 0); defer { fx.cleanup() }
        let id = try makeBook(fx)
        let lib = fx.servedLibrary()
        let served = LockedValue([lib])
        let control = makeControl(maxWait: .seconds(3600))
        let core = LibraryServerCore(config: .init(port: 0, token: "R", editToken: "W"),
                                     dataSource: Source(libraries: served), loadControl: control)
        let calls = try queuedCalls(id)
        let responses = try await responsesAfterWaiting(core, control, lib, calls) { served.set([]) }
        for (call, response) in zip(calls, responses) { #expect(response.status == .notFound, "\(call.path)") }
        #expect(try fx.db.loadViewerState(bookID: id).lastPage == 2)
    }

    /// 部分的にしか読めない本で、待つ間に先へ進んだ位置を、待つ前の位置へ戻さない。
    @Test func positionMovedWhileWaitingIsKept() async throws {
        let fx = try TestLibraryFixture(name: "IQ-MOVED", bookCount: 0); defer { fx.cleanup() }
        let id = try fx.addRealBook(zipFixtureNamed: "damaged")
        try fx.db.updateLastPage(bookID: id, lastPage: 5)
        let lib = fx.servedLibrary()
        let control = makeControl(maxWait: .seconds(3600))
        let responses = try await responsesAfterWaiting(makeCore(lib, control), control, lib, [progress(id, 1)]) {
            try fx.db.updateLastPage(bookID: id, lastPage: 9)
        }
        #expect(responses.map(\.status) == [.ok])
        #expect(try fx.db.loadViewerState(bookID: id).lastPage == 9)
    }

    // MARK: - 並ぶ前の確かめ

    /// 通れない要求は、枠が埋まっていても並ばずに断る（並べば `maxWait` 0 なので 503 になる）。
    @Test func refusalsDoNotWait() async throws {
        let fx = try TestLibraryFixture(name: "IQ-REFUSED", bookCount: 0); defer { fx.cleanup() }
        let id = try makeBook(fx)
        let bare = try fx.addRealBook(zipFixtureNamed: "two_pages")
        let lib = fx.servedLibrary()
        let control = makeControl(maxWait: .zero)
        let layout = { Call(path: "books/\(id)/page-layout", method: .post, token: "W", json: $0) }
        var cases: [(Call, HTTPResponse.Status)] = [
            (Call(path: "books/\(id)/pages/x"), .badRequest),
            (layout(#"{"page": -1, "mode": 1}"#), .badRequest),
            (layout(#"{"page": 0, "mode": 7}"#), .badRequest),
            (Call(path: "books/\(id)/entry-image"), .notFound),
            (Call(path: "books/\(bare)/cover?maxw=50"), .notFound),
            (Call(path: "books/\(id)/cover-image", method: .put, token: "W", image: Data("text".utf8)), .badRequest),
        ]
        for call in try queuedCalls(id) {
            var anonymous = call
            anonymous.token = "nobody"
            cases.append((anonymous, .unauthorized))
            if call.token == "W" {
                var reader = call
                reader.token = "R"
                cases.append((reader, .forbidden))
            }
        }
        for call in try queuedCalls(id + 100) { cases.append((call, .notFound)) }
        try await makeCore(lib, control).buildApplication().test(.router) { [cases] client in
            try await holdingSlot(control) { _ in
                for (call, status) in cases {
                    let response = try await execute(client, lib, call)
                    #expect(response.status == status, "\(call.token) \(call.path)")
                }
            }
        }
    }
}

/// 開く所と読み出す所のそれぞれで止まり、試験が進めるまで待つ 3 ページの本。
private struct StoppingContent: BookContent {
    enum Point { case open, pageCount, pageNames, damageNote, imageData }

    struct Stop: Sendable {
        let point: Point
        let resume: @Sendable () -> Void
    }

    private let reached: AsyncStream<Stop>.Continuation

    /// 開く処理は同期なので、スレッドごと止める。
    init(opening reached: AsyncStream<Stop>.Continuation) {
        self.reached = reached
        let opened = DispatchSemaphore(value: 0)
        reached.yield(Stop(point: .open) { opened.signal() })
        // 上限は、試験が途中で終わって放す側がいなくなったときに、全体を止めないためだけのもの。
        _ = opened.wait(timeout: .now() + 30)
    }

    private func stop(at point: Point) async {
        await withCheckedContinuation { continuation in
            reached.yield(Stop(point: point) { continuation.resume() })
        }
    }

    var pageCount: Int { get async throws { await stop(at: .pageCount); return 3 } }
    var pageNames: [String]? { get async { await stop(at: .pageNames); return ["1", "2", "3"] } }
    var damageNote: String? { get async { await stop(at: .damageNote); return nil } }
    func imageData(at page: Int) async throws -> Data { await stop(at: .imageData); return Data([0xFF, 0xD8]) }
}

/// Swift の共有のスレッドの外で動く実行の場。上の試験は同期の処理をスレッドごと止めるので、
/// 止めた所を放す側まで共有のスレッドを待つと、数の少ない機械で全体が止まる。
/// 本を開く処理は `Task.detached` で走り、共有のスレッドに残る。放す側をここで動かす。
private final class OwnThreads: TaskExecutor {
    private let queue = DispatchQueue(label: "ImageQueueEndpointTests.own-threads", attributes: .concurrent)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

/// 表紙の差し替えの試験に使う画像。
enum CoverSpecimen {
    static func jpeg(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        return out as Data
    }
}
