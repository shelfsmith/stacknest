// SPDX-License-Identifier: MIT
import Testing
import Foundation
import AppCore
import LibraryServer
import LibraryServerAPI
import LibraryStore
import StackroomFormat
@testable import StackNest

/// 外部ビューアの頼みで本を渡し直す処理と、参照ファイルに載せる開き直しの券。
/// `HelperLauncher` を差し替えるので、直列の `ExternalViewerSyncWiringTests` の中に置く。
extension ExternalViewerSyncWiringTests {
    @MainActor
    @Suite("外部ビューアへの本の渡し直し", .serialized)
    struct ViewerReopenHandoffTests {
        private static let viewerID = "com.example.fakeviewer"
        private struct LaunchError: Error {}

        /// 開き直しに応えられる状態（窓が開いていて、本も外部ビューアもそのまま）を作る。各試験は 1 か所だけ崩す。
        @MainActor final class Fixture {
            let env: Env
            let state: AppState
            let db: Database
            let uuid: String
            let dir: URL
            let lastReads = LastReads()
            let useChecks = Delays()
            let endpoint = EndpointFlag()
            /// 使い捨ての設定に置いた券の秘密。
            let secret: Data
            private(set) var launches = 0
            private(set) var reported: [(viewer: URL, json: [String: Any], reference: StackNestBookReference)] = []
            var launchError: (any Error)?
            /// ページ数を読む間に起きること。
            var whileCounting: () throws -> Void = {}
            private let original = (HelperLauncher.launch, HelperLauncher.launchMany, HelperLauncher.launchReporting)

            init() throws {
                let suite = ExternalViewerSyncWiringTests()
                env = try suite.makeEnv(sync: true)
                env.settings.allowsReopenFromExternalViewer = true
                secret = ServerPreferences.ensureViewerReopenSecret(defaults: env.suite)
                dir = env.base.appendingPathComponent("folder-book", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                for i in 0..<3 { try Data("p\(i)".utf8).write(to: dir.appendingPathComponent("p\(i).jpg")) }
                db = try Database.openInMemory()
                try db.migrate()
                state = AppState(bundleURL: env.base.appendingPathComponent("reopen.stacknest"))
                state.database = db
                let librarySettings = try LibrarySettings(database: db)
                state.librarySettings = librarySettings
                uuid = librarySettings.ensureLibraryUUID()
                state.viewerSettings = env.settings
                state.userExtensions = { [:] }

                let useChecks = self.useChecks
                var handoff = suite.handoff(env, endpoint: endpoint, lastReads: lastReads,
                                            sleep: { useChecks.append($0); throw CancellationError() })
                let settings = env.settings
                let defaults = env.suite
                handoff.reopenTicket = {
                    ExternalViewerHandoff.signedReopenTicket(for: $0, settings: settings, defaults: defaults)
                }
                try insertBook(id: 1, path: dir.path)
                try db.saveViewerState(bookID: 1, spreadEnabled: false, coverOffset: false, lastPage: 2)
                handoff.localPageCount = { [unowned self] _, _ in
                    try self.whileCounting()
                    return 3
                }
                state.viewerHandoff = handoff
                AppState.activeInstances.add(state)
                ServedLibraryPublisher.republish()

                HelperLauncher.launch = { [unowned self] _, _ in self.launches += 1 }
                HelperLauncher.launchMany = { [unowned self] _, _ in self.launches += 1 }
                HelperLauncher.launchReporting = { [unowned self] file, viewer in
                    let data = try Data(contentsOf: file)
                    let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                    self.reported.append((viewer, json, try StackNestBookReference.load(contentsOf: file)))
                    if let error = self.launchError { throw error }
                }
            }

            func tearDown() {
                (HelperLauncher.launch, HelperLauncher.launchMany, HelperLauncher.launchReporting) = original
                AppState.activeInstances.remove(state)
                ServedLibraryPublisher.republish()
                env.cleanup()
            }

            func insertBook(id: Int, path: String, addedAt: TimeInterval = 100) throws {
                try db.insertBook(BookRecord(
                    id: id, title: "本の題名", author: nil, genre: nil,
                    path: path, dateAdded: Date(timeIntervalSince1970: addedAt), playDate: nil,
                    bookType: 0, fileType: 2, pages: 3, myRate: 0, unseen: true,
                    keywordA: nil, keywordB: nil, keywordC: nil, neta: nil))
            }

            func claim(bookID: Int = 1, stamp: String = "added:100") -> ViewerReopenClaim {
                ViewerReopenClaim(libraryUUID: uuid, bookID: bookID, bookStamp: stamp,
                                  viewerBundleIdentifier: ViewerReopenHandoffTests.viewerID)
            }

            /// 偽のビューアの bundle id を差し替える（nil なら項目ごと消す）。
            func setViewerBundleID(_ id: String?) throws {
                let url = env.viewerApp.appendingPathComponent("Contents/Info.plist")
                var plist = try #require(try PropertyListSerialization.propertyList(
                    from: Data(contentsOf: url), options: [], format: nil) as? [String: Any])
                plist["CFBundleIdentifier"] = id
                try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
            }

            /// 設定の外部ビューアを、bundle id の違う別のアプリに変える。
            func switchToAnotherViewer() throws {
                let other = env.base.appendingPathComponent("OtherViewer.app", isDirectory: true)
                try FileManager.default.copyItem(at: env.viewerApp, to: other)
                let url = other.appendingPathComponent("Contents/Info.plist")
                var plist = try #require(try PropertyListSerialization.propertyList(
                    from: Data(contentsOf: url), options: [], format: nil) as? [String: Any])
                plist["CFBundleIdentifier"] = "com.example.other"
                try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
                env.settings.externalViewerAppPath = other.path
            }

            func removeSecret() { env.suite.removeObject(forKey: "viewer_reopen_secret") }

            func lock(_ hash: String) throws { try db.setLibrarySetting(key: "lock_password_hash", value: hash) }
        }

        private func claim(in ticket: Any?, _ f: Fixture) -> ViewerReopenClaim? {
            (ticket as? String).flatMap { ViewerReopenTicketSigner(secret: f.secret).claim(from: $0) }
        }

        // MARK: - 渡し直し

        @Test func handsTheBookOverAgain() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            let recent = UserDefaultsKeys.lastOpenedBundleURLs()

            #expect(await ViewerReopenCoordinator.reopen(f.claim()) == .handedOver)
            #expect(await ViewerReopenCoordinator.reopen(f.claim()) == .handedOver)

            #expect(f.reported.count == 2, "1 回の頼みで 1 回だけ渡す")
            #expect(f.launches == 0)
            let first = try #require(f.reported.first), second = try #require(f.reported.last)
            #expect(first.viewer.path == f.env.viewerApp.path)
            #expect(first.reference.startPage == 2, "保存済みの読書位置")
            #expect(first.reference.pageCount == 3)
            #expect(first.reference.token != second.reference.token, "頼みごとに新しい鍵")
            guard case .valid(let record) = f.env.tokens.lookup(token: second.reference.token, issuer: .localEndpoint) else {
                Issue.record("渡した鍵が有効でない"); return
            }
            #expect(record.bookID == 1)
            #expect(claim(in: first.json["reopenTicket"], f) == f.claim(), "渡し直した参照ファイルにも券が載る")
            // 既読・最後に読んだ本・最近開いたライブラリ・お知らせは変えず、使われたかの確かめも始めない。
            for _ in 0..<20 { await Task.yield() }
            #expect(f.useChecks.values.isEmpty)
            #expect(try f.db.fetchBook(id: 1)?.unseen == true)
            #expect(f.lastReads.items.isEmpty)
            #expect(UserDefaultsKeys.lastOpenedBundleURLs() == recent)
            #expect(f.state.watchNotice.notice == nil)
            #expect(f.state.error == nil)
        }

        /// 一覧に出ていない本（絞り込みで外れているなど）も、番号で引いて渡す。
        @Test func doesNotDependOnTheDisplayedBooks() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            #expect(f.state.displayedBooks.isEmpty)
            #expect(await ViewerReopenCoordinator.reopen(f.claim()) == .handedOver)
        }

        /// 施錠した書庫でも、この窓が今のパスワードで解錠していれば渡す。
        @Test func unlockedLibraryHandsTheBookOver() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            try f.lock("H1")
            f.state.markUnlocked(hash: "H1")
            #expect(await ViewerReopenCoordinator.reopen(f.claim()) == .handedOver)
            #expect(f.reported.count == 1)
        }

        // MARK: - 断り

        enum Refusal: CaseIterable, Sendable {
            case turnedOff, turnedOffWhileCounting, turnedOffAndEndpointStoppedWhileCounting
            case ticketsInvalidatedWhileCounting, ticketsInvalidatedAndPageCountFails
            case libraryClosed, otherLibrary, databaseClosed, databaseClosedWhileCounting
            case locked, passwordChanged, lockedWhileCounting
            case missingBook, otherStamp, bookRemovedWhileCounting, bookReplacedWhileCounting
            case otherViewer, viewerChangedWhileCounting, viewerWithoutBundleID, viewerWithoutSupport, viewerAppMissing, builtInViewer, epub, unreadableAsPages
            case addedExtensionFileMissing
            case pageCountFails, endpointStopped, endpointStoppedWhileCounting, referenceNotWritten, launchFails
            // 2 つ重なったときは、先に確かめる方の結果になる。
            case turnedOffAndLocked, lockedAndMissing, otherStampAndOtherViewer, otherViewerAndPageCountFails
            case lockedAndBookRemovedWhileCounting, lockedAndPageCountFailsWhileCounting

            var expected: ViewerReopenResult {
                switch self {
                case .turnedOff, .turnedOffWhileCounting, .turnedOffAndEndpointStoppedWhileCounting,
                     .turnedOffAndLocked: .disabled
                case .ticketsInvalidatedWhileCounting, .ticketsInvalidatedAndPageCountFails: .ticketInvalidated
                case .libraryClosed, .otherLibrary, .databaseClosed, .databaseClosedWhileCounting: .libraryNotOpen
                case .locked, .passwordChanged, .lockedWhileCounting, .lockedAndMissing,
                     .lockedAndBookRemovedWhileCounting, .lockedAndPageCountFailsWhileCounting: .libraryLocked
                case .missingBook, .otherStamp, .otherStampAndOtherViewer,
                     .bookRemovedWhileCounting, .bookReplacedWhileCounting: .bookNotFound
                case .otherViewer, .viewerChangedWhileCounting, .viewerWithoutBundleID, .viewerWithoutSupport, .viewerAppMissing, .builtInViewer,
                     .epub, .unreadableAsPages, .otherViewerAndPageCountFails: .viewerChanged
                case .pageCountFails, .endpointStopped, .endpointStoppedWhileCounting, .referenceNotWritten,
                     .launchFails, .addedExtensionFileMissing: .handoffFailed
                }
            }
        }

        @Test(arguments: Refusal.allCases)
        func refuses(_ refusal: Refusal) async throws {
            let f = try Fixture(); defer { f.tearDown() }
            var claim = f.claim()
            switch refusal {
            case .turnedOff: f.env.settings.allowsReopenFromExternalViewer = false
            case .turnedOffWhileCounting:
                f.whileCounting = { [unowned f] in f.env.settings.allowsReopenFromExternalViewer = false }
            case .turnedOffAndEndpointStoppedWhileCounting:
                // Turning reading-position sync off also stops the endpoint.
                f.whileCounting = { [unowned f] in
                    f.env.settings.allowsReopenFromExternalViewer = false
                    f.endpoint.running = false
                }
            case .ticketsInvalidatedWhileCounting:
                f.whileCounting = { [unowned f] in ServerPreferences.regenerateViewerReopenSecret(defaults: f.env.suite) }
            case .ticketsInvalidatedAndPageCountFails:
                f.whileCounting = { [unowned f] in
                    ServerPreferences.regenerateViewerReopenSecret(defaults: f.env.suite)
                    throw LaunchError()
                }
            case .turnedOffAndLocked:
                f.env.settings.allowsReopenFromExternalViewer = false
                try f.lock("H1")
            case .libraryClosed: AppState.activeInstances.remove(f.state)
            case .otherLibrary:
                claim = ViewerReopenClaim(libraryUUID: UUID().uuidString, bookID: 1, bookStamp: "added:100",
                                          viewerBundleIdentifier: Self.viewerID)
            case .databaseClosed: f.db.close()
            case .databaseClosedWhileCounting: f.whileCounting = { [db = f.db] in db.close() }
            case .locked: try f.lock("H1")
            case .passwordChanged:
                try f.lock("H1")
                f.state.markUnlocked(hash: "H1")
                try f.lock("H2")
            case .lockedWhileCounting: f.whileCounting = { [unowned f] in try f.lock("H1") }
            case .missingBook: claim = f.claim(bookID: 999)
            case .otherStamp: claim = f.claim(stamp: "added:101")
            case .bookRemovedWhileCounting: f.whileCounting = { [unowned f] in try f.db.deleteBook(id: 1) }
            case .bookReplacedWhileCounting:
                f.whileCounting = { [unowned f] in
                    try f.db.deleteBook(id: 1)
                    try f.insertBook(id: 1, path: f.dir.path, addedAt: 200)
                }
            case .otherViewer: try f.setViewerBundleID("com.example.other")
            case .viewerChangedWhileCounting: f.whileCounting = { [unowned f] in try f.switchToAnotherViewer() }
            case .viewerWithoutBundleID: try f.setViewerBundleID(nil)
            case .viewerWithoutSupport: try ExternalViewerSyncWiringTests.writeTypeOnlyInfoPlist(f.env.viewerApp)
            case .viewerAppMissing:
                f.env.settings.externalViewerAppPath = f.env.base.appendingPathComponent("Missing.app").path
            case .builtInViewer: f.env.settings.useBuiltInImageViewer = true
            case .epub:
                try f.insertBook(id: 2, path: f.env.base.appendingPathComponent("book.epub").path)
                claim = f.claim(bookID: 2)
            case .unreadableAsPages, .addedExtensionFileMissing:
                let file = f.env.base.appendingPathComponent("book.xyz")
                if refusal == .unreadableAsPages { try Data("x".utf8).write(to: file) }
                try f.insertBook(id: 2, path: file.path)
                f.state.userExtensions = { ["xyz": .archive] }
                f.state.canServePages = { _, _ in false }
                claim = f.claim(bookID: 2)
            case .pageCountFails: f.whileCounting = { throw LaunchError() }
            case .endpointStopped: f.endpoint.running = false
            case .endpointStoppedWhileCounting: f.whileCounting = { [unowned f] in f.endpoint.running = false }
            case .referenceNotWritten:
                // A plain file where the reference folder should be.
                try Data().write(to: f.env.base.appendingPathComponent("AppSupport"))
            case .launchFails: f.launchError = LaunchError()
            case .lockedAndMissing:
                try f.lock("H1")
                claim = f.claim(bookID: 999)
            case .otherStampAndOtherViewer:
                try f.setViewerBundleID("com.example.other")
                claim = f.claim(stamp: "added:101")
            case .otherViewerAndPageCountFails:
                try f.setViewerBundleID("com.example.other")
                f.whileCounting = { throw LaunchError() }
            case .lockedAndBookRemovedWhileCounting:
                f.whileCounting = { [unowned f] in
                    try f.lock("H1")
                    try f.db.deleteBook(id: 1)
                }
            case .lockedAndPageCountFailsWhileCounting:
                f.whileCounting = { [unowned f] in
                    try f.lock("H1")
                    throw LaunchError()
                }
            }
            let recent = UserDefaultsKeys.lastOpenedBundleURLs()
            let unlocked = f.state.isUnlocked
            let needsUnlock = f.state.needsUnlock
            let knownHash = f.state.librarySettings?.lockPasswordHash

            #expect(await ViewerReopenCoordinator.reopen(claim) == refusal.expected)

            #expect(f.launches == 0, "いつもの開き方に進まない")
            #expect(f.reported.count == (refusal == .launchFails ? 1 : 0))
            #expect(f.useChecks.values.isEmpty)
            #expect(f.lastReads.items.isEmpty)
            #expect(UserDefaultsKeys.lastOpenedBundleURLs() == recent)
            #expect(f.state.watchNotice.notice == nil)
            #expect(f.state.error == nil)
            #expect(f.state.isUnlocked == unlocked)
            #expect(f.state.needsUnlock == needsUnlock)
            #expect(f.state.librarySettings?.lockPasswordHash == knownHash)
            if f.db.isOpen, let book = try f.db.fetchBook(id: 1) { #expect(book.unseen) }
        }

        /// 今のビューアを確かめる間に書庫が閉じたら、「渡せなかった」ではなく「開いていない」と答える。
        @Test func libraryClosedWhileCheckingTheViewer() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            try f.insertBook(id: 2, path: f.env.base.appendingPathComponent("book.xyz").path)
            f.state.userExtensions = { ["xyz": .archive] }
            f.state.canServePages = { [state = f.state] _, _ in
                await MainActor.run {
                    state.database = nil
                    state.librarySettings = nil
                }
                return true
            }
            #expect(await ViewerReopenCoordinator.reopen(f.claim(bookID: 2)) == .libraryNotOpen)
            #expect(f.reported.isEmpty)
            #expect(f.launches == 0)
        }

        /// 足した拡張子の本を読めないと分かるまでに設定がオフになったら、読めない理由より先にそちらを答える。
        @Test func turnedOffWhileCheckingUnreadablePages() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            try f.insertBook(id: 2, path: f.env.base.appendingPathComponent("book.xyz").path)
            f.state.userExtensions = { ["xyz": .archive] }
            f.state.canServePages = { [settings = f.env.settings] _, _ in
                await MainActor.run { settings.allowsReopenFromExternalViewer = false }
                return false
            }
            #expect(await ViewerReopenCoordinator.reopen(f.claim(bookID: 2)) == .disabled)
            #expect(f.reported.isEmpty)
        }

        /// 設定がオンでも、秘密が無ければ渡さない。
        @Test func refusesWithoutASecret() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            f.removeSecret()
            #expect(await ViewerReopenCoordinator.reopen(f.claim()) == .ticketInvalidated)
            #expect(f.reported.isEmpty)
        }

        /// 足した拡張子の本を読めるか確かめる間に本が消えたら渡さない。
        @Test func bookRemovedWhileCheckingThePages() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            try f.insertBook(id: 2, path: f.env.base.appendingPathComponent("book.xyz").path)
            f.state.userExtensions = { ["xyz": .archive] }
            f.state.canServePages = { [db = f.db] _, _ in
                try? db.deleteBook(id: 2)
                return true
            }
            #expect(await ViewerReopenCoordinator.reopen(f.claim(bookID: 2)) == .bookNotFound)
            #expect(f.reported.isEmpty)
        }

        /// 足した拡張子の一覧は 1 回の頼みで 1 度だけ読む（途中で変わっても、確かめと用意が食い違わない）。
        @Test func readsTheUserExtensionsOncePerRequest() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            var reads = 0
            f.state.userExtensions = { reads += 1; return [:] }
            #expect(await ViewerReopenCoordinator.reopen(f.claim()) == .handedOver)
            #expect(reads == 1)
        }

        // MARK: - どの窓で渡すか

        /// 同じ UUID の書庫が 2 つ開いていたら、127.0.0.1 の口と同じく配信の一覧の先頭の方で渡す。
        @Test(arguments: [true, false])
        func usesTheLibraryTheEndpointServes(unlockedFirst: Bool) async throws {
            let f = try Fixture(); defer { f.tearDown() }
            let db = try Database.openInMemory()
            try db.migrate()
            try db.setLibrarySetting(key: "library_uuid", value: f.uuid)
            try db.setLibrarySetting(key: "lock_password_hash", value: "H1")
            let twin = AppState(bundleURL: f.env.base.appendingPathComponent("twin.stacknest"))
            twin.database = db
            twin.librarySettings = try LibrarySettings(database: db)
            twin.viewerSettings = f.env.settings
            twin.viewerHandoff = f.state.viewerHandoff
            AppState.activeInstances.add(twin)
            defer { AppState.activeInstances.remove(twin) }
            ServedLibraryPublisher.republish()
            let entries = ServedLibraryPublisher.directory.current()
            let main = entries.filter { $0.library.bundleURL == f.state.bundleURL }
            let other = entries.filter { $0.library.bundleURL == twin.bundleURL }
            try #require(main.count == 1 && other.count == 1)
            let rest = entries.filter { $0.library.uuid != f.uuid }
            // No suspension between here and the lookup, so other suites cannot republish in between.
            ServedLibraryPublisher.directory.replace((unlockedFirst ? main + other : other + main) + rest)
            let result = await ViewerReopenCoordinator.reopen(f.claim())
            #expect(result == (unlockedFirst ? .handedOver : .libraryLocked))
            #expect(f.reported.count == (unlockedFirst ? 1 : 0))
        }

        /// 登録と一覧に残っていても、閉じかけの窓では渡さない。
        @Test func closingWindowIsNotUsed() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            let entries = ServedLibraryPublisher.directory.current()
            f.state.librarySettings?.backupEnabled = false
            f.state.closeBundle()
            #expect(f.state.isClosing)
            AppState.activeInstances.add(f.state)
            ServedLibraryPublisher.directory.replace(entries)
            #expect(await ViewerReopenCoordinator.reopen(f.claim()) == .libraryNotOpen)
            #expect(f.reported.isEmpty)
        }

        /// 用意の後に施錠されたら、渡す直前の確かめ直しで断る。
        @Test func rechecksTheLockRightBeforeDelivering() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            let book = try #require(try f.db.fetchBook(id: 1))
            let viewer = try #require(await f.state.reopenViewer(for: book, userExtensions: [:]))
            let prepared = try await f.state.prepareReopenHandoff(book, viewer: viewer, userExtensions: [:]).get()
            try f.lock("H1")
            #expect(await f.state.deliverReopened(prepared, viewer: viewer) == .libraryLocked)
            #expect(f.reported.isEmpty)
        }

        @Test func mapsEveryFailure() {
            #expect(AppState.reopenResult(for: .libraryLocked) == .libraryLocked)
            let others: [ExternalViewerHandoff.Failure] = [
                .localEndpointNotRunning, .pageCountUnavailable, .tokenUnavailable, .unsupportedByServer,
                .referenceNotWritten, .launchFailed("x"), .cancelled,
            ]
            for failure in others { #expect(AppState.reopenResult(for: failure) == .handoffFailed) }
        }

        // MARK: - いつもの受け渡しに載せる券

        /// 参照ファイルの JSON（いつもの受け渡し）。参照ファイルで渡さなければ nil。
        private func ordinaryHandoff(_ f: Fixture) async throws -> [String: Any]? {
            var file: URL?
            HelperLauncher.launch = { url, _ in file = url }
            let book = try #require(try f.db.fetchBook(id: 1))
            await f.state.openInExternalViewerSyncing([book])
            let opened = try #require(file)
            guard opened.pathExtension == "stacknestbook" else { return nil }
            return try JSONSerialization.jsonObject(with: Data(contentsOf: opened)) as? [String: Any]
        }

        @Test func ordinaryHandoffCarriesATicket() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            let json = try #require(try await ordinaryHandoff(f))
            #expect(claim(in: json["reopenTicket"], f) == f.claim())
            #expect(try f.db.fetchBook(id: 1)?.unseen == false, "いつもの受け渡しは今までどおり既読にする")
        }

        @Test func ordinaryHandoffWithoutTheSettingHasNoTicket() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            f.env.settings.allowsReopenFromExternalViewer = false
            let json = try #require(try await ordinaryHandoff(f))
            #expect(json["reopenTicket"] == nil)
        }

        @Test func ordinaryHandoffWithoutASecretHasNoTicket() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            f.removeSecret()
            let json = try #require(try await ordinaryHandoff(f))
            #expect(json["reopenTicket"] == nil)
            #expect(ServerPreferences.viewerReopenSecretIfPresent(defaults: f.env.suite) == nil, "受け渡しで秘密を作らない")
        }

        /// 用意の途中で同期がオフになったら、券は載せない。
        @Test func syncTurnedOffWhileCountingHasNoTicket() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            let book = try #require(try f.db.fetchBook(id: 1))
            let viewer = try #require(await f.state.reopenViewer(for: book, userExtensions: [:]))
            let withSync = try await f.state.prepareReopenHandoff(book, viewer: viewer, userExtensions: [:]).get()
            #expect(withSync.reference.reopenTicket != nil)
            f.whileCounting = { [unowned f] in f.env.settings.syncsReadingPositionWithExternalViewer = false }
            let withoutSync = try await f.state.prepareReopenHandoff(book, viewer: viewer, userExtensions: [:]).get()
            #expect(withoutSync.reference.reopenTicket == nil)
        }

        /// 渡し直しでは動かさないものが、いつもの受け渡しでは動く。
        @Test func ordinaryHandoffRecordsTheBookAndChecksItsUse() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            let book = try #require(try f.db.fetchBook(id: 1))
            f.state.openBooks([book])
            try await waitUntil("the use check") { !f.useChecks.values.isEmpty }
            #expect(f.launches == 1)
            #expect(f.reported.isEmpty)
            #expect(f.lastReads.items.count == 1)
            #expect(try f.db.fetchBook(id: 1)?.unseen == false)
        }

        @Test func ordinaryHandoffWithoutSyncOpensTheFile() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            f.env.settings.syncsReadingPositionWithExternalViewer = false
            #expect(try await ordinaryHandoff(f) == nil)
        }

        @Test func ordinaryHandoffToAViewerWithoutBundleIDHasNoTicket() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            try f.setViewerBundleID(nil)
            let json = try #require(try await ordinaryHandoff(f))
            #expect(json["reopenTicket"] == nil)
        }

        /// リモートの本には券を載せない（中継の URL は 127.0.0.1 なので、付ければ載ってしまう）。
        @Test func remoteBookHasNoTicket() async throws {
            let f = try Fixture(); defer { f.tearDown() }
            var file: URL?
            HelperLauncher.launch = { url, _ in file = url }
            let viewer = try #require(HelperLauncher.referenceViewer(category: .archive, settings: f.env.settings))
            let suite = ExternalViewerSyncWiringTests()
            var asked = 0
            var handoff = f.state.viewerHandoff
            handoff.reopenTicket = { _ in asked += 1; return "a.b" }
            let failure = await handoff.openRemote(
                book: suite.remoteBook(id: 65, filename: "a.zip", lastPage: 0), manifest: suite.archiveManifest(),
                viewer: viewer, serverID: UUID(), serverBase: URL(string: "http://127.0.0.1:1/")!,
                libraryUUID: "LIB-X", startPage: 0, settings: f.env.settings,
                issue: {
                    ViewerTokenReply(token: "VIEWER-TOKEN", expiresAt: Date(timeIntervalSince1970: 4_000_000_000),
                                     tokenID: "TID-1")
                },
                fetchStatus: { _ in throw CancellationError() })
            #expect(failure == nil)
            let written = try Data(contentsOf: try #require(file))
            let json = try #require(try JSONSerialization.jsonObject(with: written) as? [String: Any])
            #expect(json["reopenTicket"] == nil)
            #expect(asked == 0)
        }

        // MARK: - 本物の券の作り方

        /// 3 つの条件（開き直しの設定・同期・秘密）を 1 つずつ欠く。ほかの 2 つは満たしている。
        @Test func signsOnlyWhenAllowedAndASecretExists() throws {
            let f = try Fixture(); defer { f.tearDown() }
            let settings = f.env.settings
            let defaults = f.env.suite
            func ticket() -> String? {
                ExternalViewerHandoff.signedReopenTicket(for: f.claim(), settings: settings, defaults: defaults)
            }
            #expect(claim(in: ticket(), f) == f.claim())
            settings.allowsReopenFromExternalViewer = false
            #expect(ticket() == nil)
            settings.allowsReopenFromExternalViewer = true
            settings.syncsReadingPositionWithExternalViewer = false
            #expect(ticket() == nil)
            settings.syncsReadingPositionWithExternalViewer = true
            #expect(ticket() != nil)
            f.removeSecret()
            #expect(ticket() == nil)
            #expect(ServerPreferences.viewerReopenSecretIfPresent(defaults: defaults) == nil, "ここで秘密を作らない")
        }
    }
}
