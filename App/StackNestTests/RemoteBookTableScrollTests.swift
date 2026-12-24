// SPDX-License-Identifier: MIT
import Testing
import AppKit
import AppCore
import LibraryServerAPI
import LibraryStore
import RemoteClient
@testable import StackNest

/// `/books` に 0 冊を返す URLProtocol。`reload()` で `listScrollResetVersion` を増やすためだけに使う（一覧の中身は試験が入れる）。
/// `G76RemoteSearchStub` は記録を static に持ち、並んで走る別の組と混ざるので使わない。
private final class EmptyBooksStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let isBooks = url.path.hasSuffix("/books")
        let body = isBooks
            ? try! JSONEncoder().encode(BookPageDTO(items: [], total: 0, page: 1, perPage: 100))
            : Data("{}".utf8)
        let resp = HTTPURLResponse(url: url, statusCode: isBooks ? 200 : 404, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// リモートの一覧を空にしてから入れ直したとき、先頭の行が列見出しに隠れないこと。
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

    private func books(_ ids: ClosedRange<Int>) -> [BookListItemDTO] {
        ids.map { id in
            BookListItemDTO(
                id: id, title: "本 \(id)", author: nil, series: nil, volume: nil, rating: 0, unseen: true,
                bookType: 0, pages: 20, lastPage: 0, lastReadAt: nil, dateAdded: Date(timeIntervalSince1970: 0),
                hasCover: false, coverVersion: nil, filename: "a.zip")
        }
    }

    private func makeHarness() throws -> Harness {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [EmptyBooksStub.self]
        let client = RemoteLibraryClient(baseURL: URL(string: "http://127.0.0.1:1/")!, deviceToken: "device",
                                         session: URLSession(configuration: cfg))
        let state = RemoteLibraryState(
            client: client, serverID: UUID(), libraryUUID: "LIB-\(UUID().uuidString)",
            libraryName: "テスト", locked: false, libraryToken: nil,
            coverCache: RemoteCoverCache(cache: nil, serverID: nil, libraryUUID: nil))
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
