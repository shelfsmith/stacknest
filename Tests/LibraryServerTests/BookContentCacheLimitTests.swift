// SPDX-License-Identifier: MIT
import AppCore
import Foundation
import LibraryStore
import StackNestL10n
import Testing
@testable import LibraryServer

/// 開いた本を保持する数と、開く処理の分け合い。開く処理は手で止めて順序を作り、実時間では待たない。
@Suite("BookContentCache limit", .serialized, .timeLimit(.minutes(1)))
struct BookContentCacheLimitTests {
    /// 実在しないパスの行。stat できないので、保存された mtime と size がそのまま基準になる。
    private static func row(_ id: Int, size: Int64 = 1) -> BookRow {
        row(id, path: "/no-such-folder/\(id).zip", size: size)
    }

    private static func row(_ id: Int, path: String, size: Int64 = 1) -> BookRow {
        BookRow(
            id: id, title: "Book", author: nil, genre: nil, path: path,
            dateAdded: Date(), playDate: nil, bookType: 0, fileType: 0,
            pages: nil, rating: 0, unseen: false,
            keywordA: nil, keywordB: nil, keywordC: nil, neta: nil,
            fileSize: size, fileMtime: 1_000)
    }

    private static func cache(_ opener: Opener, maxEntries: Int = 4, ttlSeconds: Int = 300) -> BookContentCache {
        BookContentCache(ttlSeconds: ttlSeconds, maxEntries: maxEntries, userExtensions: { [:] },
                         makeContent: { path, _ in try opener.open(path) })
    }

    /// 要求を 1 つ通し、返った本が何回目の open のものかを返す。
    @discardableResult
    private static func openNumber(_ cache: BookContentCache, _ row: BookRow) async throws -> Int {
        let content = try await cache.content(for: row, libraryUUID: "L", servedBundles: [])
        return try #require(content as? StubContent).number
    }

    // MARK: 数の上限

    @Test func keepsTheMostRecentlyUsed() async throws {
        let opener = Opener()
        let cache = Self.cache(opener, maxEntries: 2)
        let (a, b, c) = (Self.row(1), Self.row(2), Self.row(3))
        for row in [a, b, a, c] { try await Self.openNumber(cache, row) }
        #expect(opener.count == 3)

        try await Self.openNumber(cache, a)
        try await Self.openNumber(cache, c)
        #expect(opener.count == 3, "a and c are still open")
        try await Self.openNumber(cache, b)
        #expect(opener.count == 4, "b was the least recently used")
    }

    @Test func droppedBookStillServesItsHolder() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bcc-limit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var rows: [BookRow] = []
        for (id, name) in [(1, "three_pages"), (2, "two_pages")] {
            let source = try #require(
                Bundle.module.url(forResource: name, withExtension: "zip", subdirectory: "Fixtures"))
            let copy = dir.appendingPathComponent("\(name).zip")
            try FileManager.default.copyItem(at: source, to: copy)
            rows.append(Self.row(id, path: copy.path))
        }
        let opens = Opener()
        let cache = BookContentCache(ttlSeconds: 300, maxEntries: 1, userExtensions: { [:] }, makeContent: {
            _ = try opens.open($0)
            return try BookContentFactory.make(path: $0, userExtensions: $1)
        })

        let held = try await cache.content(for: rows[0], libraryUUID: "L", servedBundles: [])
        let first = try await held.imageData(at: 0)
        _ = try await cache.content(for: rows[1], libraryUUID: "L", servedBundles: [])

        // The holder keeps reading, including pages it had not reached yet.
        #expect(try await held.imageData(at: 0) == first)
        #expect(try await !held.imageData(at: 2).isEmpty)
        let reopened = try await cache.content(for: rows[0], libraryUUID: "L", servedBundles: [])
        #expect(opens.count == 3)
        #expect(try await reopened.imageData(at: 0) == first)
    }

    @Test func coreTakesTheLimitFromItsLoadControl() {
        var limits = RequestLimits()
        limits.openBooks = 3
        let core = LibraryServerCore(
            config: .init(port: 0, token: "tk"),
            dataSource: StaticLibraryDataSource(libraries: []),
            loadControl: RequestLoadControl(limits: limits))
        #expect(core.contentCache.maxEntries == 3)
    }

    @Test func expiredBookIsOpenedAgain() async throws {
        let opener = Opener()
        let cache = Self.cache(opener, ttlSeconds: 0)
        #expect(try await Self.openNumber(cache, Self.row(1)) == 1)
        #expect(try await Self.openNumber(cache, Self.row(1)) == 2)
    }

    // MARK: 開く処理

    @Test func opensOnceForConcurrentRequests() async throws {
        let opener = Opener(holding: [1])
        defer { opener.releaseAll() }
        let cache = Self.cache(opener)
        let row = Self.row(1)
        let requests = (0..<8).map { _ in Task { try await Self.openNumber(cache, row) } }
        try await eventually("all requests wait") { await cache.waitingRequests == 8 }
        opener.releaseAll()
        for request in requests { #expect(try await request.value == 1) }
        #expect(opener.count == 1)
        #expect(await cache.waitingRequests == 0)
    }

    @Test func slowOpenDoesNotBlockOtherBooks() async throws {
        let opener = Opener(holding: [1])
        defer { opener.releaseAll() }
        let cache = Self.cache(opener)
        let slow = Task { try await Self.openNumber(cache, Self.row(1)) }
        try await eventually("the slow open starts") { opener.count == 1 }

        #expect(try await Self.openNumber(cache, Self.row(2)) == 2)
        #expect(opener.finished == [2], "the other book must return while the slow one is still opening")
        opener.releaseAll()
        #expect(try await slow.value == 1)
    }

    @Test func cancelledRequestLeavesTheOthersWaiting() async throws {
        let opener = Opener(holding: [1])
        defer { opener.releaseAll() }
        let cache = Self.cache(opener)
        let row = Self.row(1)
        let cancelled = Task { try await Self.openNumber(cache, row) }
        try await eventually("the first request waits") { await cache.waitingRequests == 1 }
        let other = Task { try await Self.openNumber(cache, row) }
        try await eventually("both wait") { await cache.waitingRequests == 2 }
        cancelled.cancel()
        opener.releaseAll()
        #expect(try await other.value == 1)
        _ = await cancelled.result
        #expect(try await Self.openNumber(cache, row) == 1)
        #expect(opener.count == 1)
    }

    @Test func failedOpenIsNotRemembered() async throws {
        let opener = Opener(failing: [1])
        let cache = Self.cache(opener)
        let row = Self.row(1)
        await #expect(throws: BookContentError.pdfUnopenable(row.path ?? "")) {
            try await Self.openNumber(cache, row)
        }
        #expect(try await Self.openNumber(cache, row) == 2)
        #expect(try await Self.openNumber(cache, row) == 2)
    }

    @Test func lateOldOpenDoesNotReplaceTheNewOne() async throws {
        let opener = Opener(holding: [1])
        defer { opener.releaseAll() }
        let cache = Self.cache(opener)
        let old = Task { try await Self.openNumber(cache, Self.row(1, size: 1)) }
        try await eventually("the old open starts") { opener.count == 1 }

        #expect(try await Self.openNumber(cache, Self.row(1, size: 2)) == 2)
        opener.releaseAll()
        #expect(try await old.value == 1)
        #expect(try await Self.openNumber(cache, Self.row(1, size: 2)) == 2)
        #expect(opener.count == 2)
    }

    /// 開いている間に原本が変わった結果は残さず、ほかの本の場所も取らない。
    @Test func bookChangedWhileOpeningIsNotKept() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("bcc-change-\(UUID().uuidString).zip")
        try Data("old".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let opener = Opener(holding: [2])
        defer { opener.releaseAll() }
        let cache = Self.cache(opener, maxEntries: 1)
        try await Self.openNumber(cache, Self.row(2))
        let changing = Task { try await Self.openNumber(cache, Self.row(1, path: file.path)) }
        try await eventually("the open starts") { opener.count == 2 }
        try Data("new contents".utf8).write(to: file)
        opener.releaseAll()
        #expect(try await changing.value == 2)
        #expect(try await Self.openNumber(cache, Self.row(2)) == 1, "the other book must still be open")
    }

    @Test func opensInTheLanguageOfTheRequest() async throws {
        let opener = Opener()
        let cache = Self.cache(opener)
        for (id, language) in [(1, L10nLang.en), (2, .ja)] {
            try await L10nLang.$requestOverride.withValue(language) {
                _ = try await Self.openNumber(cache, Self.row(id))
            }
        }
        #expect(opener.languages == [.en, .ja])
    }
}

private struct StubContent: BookContent {
    let number: Int
    var pageCount: Int { get async throws { 1 } }
    func imageData(at page: Int) async throws -> Data { Data() }
}

/// 開いた回数を数え、決めた回（1 から数える）の open を `releaseAll` まで止める、または失敗させる。
private final class Opener: @unchecked Sendable {
    private let condition = NSCondition()
    private let holding: Set<Int>
    private let failing: Set<Int>
    private var released = false
    private var started = 0
    private var finishedNumbers: [Int] = []
    private var seenLanguages: [L10nLang?] = []

    init(holding: Set<Int> = [], failing: Set<Int> = []) {
        self.holding = holding
        self.failing = failing
    }

    var count: Int { condition.withLock { started } }
    var finished: [Int] { condition.withLock { finishedNumbers } }
    var languages: [L10nLang?] { condition.withLock { seenLanguages } }

    func releaseAll() {
        condition.withLock {
            released = true
            condition.broadcast()
        }
    }

    func open(_ path: String) throws -> StubContent {
        try condition.withLock {
            started += 1
            let number = started
            seenLanguages.append(L10nLang.requestOverride)
            // The time limit only keeps a broken cache from hanging the test run.
            let giveUp = Date(timeIntervalSinceNow: 10)
            while holding.contains(number), !released, condition.wait(until: giveUp) {}
            finishedNumbers.append(number)
            if failing.contains(number) { throw BookContentError.pdfUnopenable(path) }
            return StubContent(number: number)
        }
    }
}

private struct NeverHappened: Error, CustomStringConvertible { let description: String }

private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
    let giveUp = ContinuousClock.now.advanced(by: .seconds(20))
    while ContinuousClock.now < giveUp {
        if await condition() { return }
        await Task.yield()
    }
    throw NeverHappened(description: "never happened: \(what)")
}
