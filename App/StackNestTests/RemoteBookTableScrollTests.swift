// SPDX-License-Identifier: MIT
import Testing
import AppKit
import AppCore
import LibraryServerAPI
import LibraryStore
import RemoteClient
@testable import StackNest

private func books(_ ids: ClosedRange<Int>) -> [BookListItemDTO] {
    ids.map { id in
        BookListItemDTO(
            id: id, title: "本 \(id)", author: nil, series: nil, volume: nil, rating: 0, unseen: true,
            bookType: 0, pages: 20, lastPage: 0, lastReadAt: nil, dateAdded: Date(timeIntervalSince1970: 0),
            hasCover: false, coverVersion: nil, filename: "a.zip")
    }
}

/// `/books` に、検索語が無ければ 0 冊、あれば 200 冊を返す URLProtocol。`reload()` で `listScrollResetVersion` を増やすために使う。
/// `G76RemoteSearchStub` は記録を static に持ち、並んで走る別の組と混ざるので使わない。
private final class ScrollResetBooksStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let isBooks = url.path.hasSuffix("/books")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value
        let items = (query ?? "").isEmpty ? [] : books(1...200)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let body = isBooks
            ? try! encoder.encode(BookPageDTO(items: items, total: items.count, page: 1, perPage: 200))
            : Data("{}".utf8)
        let resp = HTTPURLResponse(url: url, statusCode: isBooks ? 200 : 404, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// リセットの後に先頭の行が列見出しに隠れないこと、位置を保つ入れ替えでは動かないこと。
@MainActor
@Suite("リモートの一覧のスクロール位置")
struct RemoteBookTableScrollTests {
    private struct Harness {
        let state: RemoteLibraryState
        let coordinator: RemoteBookTableCoordinator
        let table: RemoteKeyTableView
        let scroll: NSScrollView
        let window: NSWindow

        /// 列見出しの下に先頭の行がちょうど見える位置。
        @MainActor var top: CGFloat { -scroll.contentView.contentInsets.top }
        @MainActor var origin: NSPoint { scroll.contentView.bounds.origin }

        @MainActor func sync() {
            coordinator.syncFromState()
            window.layoutIfNeeded()
        }

        @MainActor func show(_ books: [BookListItemDTO]) {
            state.books = books
            sync()
        }

        /// 絞り込みや棚の切り替えと同じ: 一覧を空にして版を増やし、空の間に 1 回同期する。
        @MainActor func resetToEmpty() async {
            let version = state.listScrollResetVersion
            await state.reload()
            #expect(state.listScrollResetVersion == version + 1)
            #expect(state.books.isEmpty)
            sync()
            #expect(table.numberOfRows == 0)
        }
    }

    private func makeHarness() throws -> Harness {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ScrollResetBooksStub.self]
        let client = RemoteLibraryClient(baseURL: URL(string: "http://127.0.0.1:1/")!, deviceToken: "device",
                                         session: URLSession(configuration: cfg))
        let state = RemoteLibraryState(
            client: client, serverID: UUID(), libraryUUID: "LIB-\(UUID().uuidString)",
            libraryName: "テスト", locked: false, libraryToken: nil,
            coverCache: RemoteCoverCache(cache: nil, serverID: nil, libraryUUID: nil),
            prefs: .temporary())
        let db = try Database.openInMemory()
        try db.migrate()
        let settings = try LibrarySettings(database: db)
        // 列の幅の合計を窓（600）より広くして、横にも動かせるようにする。
        settings.columnWidths = Dictionary(uniqueKeysWithValues: BookColumn.allCases.map { ($0.rawValue, 300.0) })

        let coordinator = RemoteBookTableCoordinator(state: state, settings: settings)
        let table = RemoteKeyTableView()
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.dataSource = coordinator
        table.delegate = coordinator
        coordinator.tableView = table
        coordinator.installColumns(in: table)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        window.contentView = scroll
        coordinator.scrollView = scroll
        return Harness(state: state, coordinator: coordinator, table: table, scroll: scroll, window: window)
    }

    private func scrollTo(row: Int, _ h: Harness) {
        h.table.scrollRowToVisible(row)
        h.window.layoutIfNeeded()
    }

    @Test("空にしてから入れ直すと先頭の行が列見出しの下に見える", arguments: [0, 150])
    func emptyThenFilledShowsTheFirstRow(startRow: Int) async throws {
        let h = try makeHarness()
        h.show(books(1...200))
        scrollTo(row: startRow, h)
        #expect(h.top < 0, "列見出しの分の余白があること")
        #expect((h.origin.y > 0) == (startRow > 0))

        await h.resetToEmpty()
        h.show(books(1...200))
        #expect(h.origin.y == h.top)
    }

    @Test("末尾にいて位置が動かなくても、End と Page Down で続きを求め直す", arguments: [119, 121] as [UInt16])
    func theEndCanAskForMoreWithoutMoving(keyCode: UInt16) async throws {
        let h = try makeHarness()
        h.state.scrollMode = .infinite
        h.state.query = "x"
        await h.state.reload()   // 検索欄が変わると、必ず読み直しが続く
        h.table.onNavKey = { [weak c = h.coordinator] in c?.handleNavKey($0) }
        h.show(books(1...200))
        h.state.selection = 200
        scrollTo(row: 199, h)
        h.state.total = 400
        let before = h.origin

        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode))
        h.table.keyDown(with: key)
        #expect(h.origin == before)
        for _ in 0..<400 where h.state.books.count < 400 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(h.state.books.count == 400)
    }

    @Test("空にしてから入れ直しても横の位置は変わらない")
    func horizontalPositionIsKept() async throws {
        let h = try makeHarness()
        h.show(books(1...200))
        h.scroll.contentView.scroll(to: NSPoint(x: 120, y: h.top))
        h.scroll.reflectScrolledClipView(h.scroll.contentView)
        #expect(h.origin.x == 120)

        await h.resetToEmpty()
        h.show(books(1...200))
        #expect(h.origin.x == 120)
    }

    /// 正規表現の検索は、取れるまで一覧を空にせず、入れ替えと同時に版を増やす。
    @Test("空にせずに版が増えたときも先頭の行へ戻る")
    func aResetWithoutAnEmptyListReturnsToTheFirstRow() async throws {
        let h = try makeHarness()
        h.show(books(1...200))
        scrollTo(row: 150, h)
        h.scroll.contentView.scroll(to: NSPoint(x: 120, y: h.origin.y))
        h.scroll.reflectScrolledClipView(h.scroll.contentView)
        #expect(h.origin.x == 120)

        let version = h.state.listScrollResetVersion
        h.state.query = "/a/"
        await h.state.reload()
        #expect(h.state.listScrollResetVersion == version + 1)
        #expect(h.state.books.count == 200)
        #expect(h.origin.y > 0, "同期の前はまだ動いていないこと")

        h.sync()
        #expect(h.origin.y == h.top)
        #expect(h.origin.x == 120)
    }

    @Test("版を増やさない入れ替えでは動かない")
    func aLiveRefreshDoesNotScroll() throws {
        let h = try makeHarness()
        h.show(books(1...200))
        scrollTo(row: 150, h)
        let y = h.origin.y
        #expect(y > 0)

        h.show(books(2...201))
        #expect(h.origin.y == y)
    }
}
