// SPDX-License-Identifier: MIT
import Testing
import StackNestTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import HTTPTypes
import AppCore
import LibraryServerAPI
@testable import LibraryServer

/// G75（spec §2・C5）: 文書の x-stacknest-lock がコードの施錠の門と一致すること。
/// 施錠した書庫を 1 つ配ったサーバに、書庫の鍵（X-Library-Token）を付けずに admin の鍵で文書の全操作を呼ぶ。
/// - 施錠が要る操作（`OpenAPICompletenessTests.isLockChecked`）: 403 かつ `X-Library-Locked: 1`。
/// - それ以外（`x-stacknest-lock: none`・書庫の道でない操作）: 「403 かつ `X-Library-Locked`」にならない。
///   中継の道は admin の鍵で tier の 403 になるので、状態だけでなくヘッダと組で見る。
/// `/local` の 5 本（open・close・finder-tags）と、受け口が無いと施錠の門より前に 501 で止まる操作
/// （scan-now・import-existing・viewer-token・rename-files）には、数えるだけの偽の受け口をつなぐ。
@Suite("G75: 文書の施錠とコードの施錠")
struct OpenAPILockProbeTests {
    private static let lockedHeader = HTTPField.Name("X-Library-Locked")!
    private static let password = "g75-lock"

    /// 施錠の確かめ方。
    enum Probe: Equatable {
        /// 施錠が要る: 403＋X-Library-Locked: 1。
        case locked
        /// 施錠を見ない: 403＋X-Library-Locked にならない。
        case notLocked
        /// 呼ばない（理由付き）。
        case skipped(String)
    }

    /// 呼ばない操作 → 理由。
    static let notProbed: [String: String] = [
        "POST /libraries/{lib}/unlock": "施錠した書庫を開ける入口そのもの（x-stacknest-lock: none の名指しの例外。鍵が無くて通るのが仕様で、本文の無い呼び出しは 400）",
        "GET /events": "SSE の流れは心拍で続き切れないので、.router の試験では応答が終わらない",
    ]

    /// 本文を送らないと施錠の門・受け口に届かない操作 → 最小の本文。
    /// 施錠が要る操作は、門が本文を読むより前にあるので空のまま（ここに足さない）。
    static func body(for op: OpenAPIOperation, library: String) -> String? {
        switch op.key {
        case "POST /local/libraries/open": return #"{"path":"/nonexistent/g75.stacknest"}"#
        case "POST /local/libraries/close": return #"{"uuid":"\#(library)"}"#
        case "PUT /local/libraries/{uuid}/finder-tags": return #"{"field":null}"#
        default: return nil
        }
    }

    static func probe(for op: OpenAPIOperation) -> Probe {
        if let reason = notProbed[op.key] { return .skipped(reason) }
        return OpenAPICompletenessTests.isLockChecked(op) ? .locked : .notLocked
    }

    /// 偽の受け口が呼ばれた回数（名前ごと）。
    final class CallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        func hit(_ name: String) { lock.withLock { counts[name, default: 0] += 1 } }
        func count(_ name: String) -> Int { lock.withLock { counts[name] ?? 0 } }
    }

    /// どの操作も、施錠が要るか・要らないか・理由を付けて呼ばないかのどれかに入ること。
    @Test func everyOperationIsProbedOrSkippedWithAReason() throws {
        let ops = try OpenAPISpecReader.operations(in: OpenAPISpecReader.specText())
        let stale = Set(Self.notProbed.keys).subtracting(ops.map(\.key))
        #expect(stale.isEmpty, "呼ばない操作の表にあって文書に無い（表が古い）: \(stale.sorted())")
        // 読み方が壊れて片方に寄れば、下の試験は片側を確かめずに通ってしまう。
        #expect(ops.contains { Self.probe(for: $0) == .locked }, "施錠が要る操作が 1 つも無い")
        #expect(ops.contains { Self.probe(for: $0) == .notLocked && $0.fields["x-stacknest-lock"] == "none" },
                "x-stacknest-lock: none の操作が 1 つも無い")
        #expect(ops.contains { Self.probe(for: $0) == .notLocked && $0.fields["x-stacknest-lock"] == nil },
                "書庫の道でない操作が 1 つも無い")
    }

    /// `x-stacknest-lock: none` の操作を名指しで固定する。前置きの式（isLockChecked）では、
    /// `/libraries/{lib}`・`/local/libraries/{uuid}` の外の道から none を消しても下の試験は落ちないので、ここで見る。
    /// 道を足して none を付ける・外すときは、この表と数を一緒に直す。
    static let expectedLockNone: Set<String> = [
        "GET /libraries",
        "POST /libraries/{lib}/unlock",
        "GET /viewer-tokens/{tokenID}",
        "GET /events",
        "POST /local/libraries/open",
        "POST /local/libraries/close",
        "GET /local/libraries/{uuid}/finder-tags",
        "PUT /local/libraries/{uuid}/finder-tags",
        "POST /local/libraries/{uuid}/finder-tags/resync",
    ]

    @Test func lockNoneOperationsAndSplitArePinned() throws {
        let ops = try OpenAPISpecReader.operations(in: OpenAPISpecReader.specText())
        let none = Set(ops.filter { $0.fields["x-stacknest-lock"] == "none" }.map(\.key))
        #expect(none == Self.expectedLockNone,
                "x-stacknest-lock: none の操作が表と違う。多い: \(none.subtracting(Self.expectedLockNone).sorted())・足りない: \(Self.expectedLockNone.subtracting(none).sorted())")
        let locked = ops.filter { Self.probe(for: $0) == .locked }.count
        let notLocked = ops.filter { Self.probe(for: $0) == .notLocked }.count
        let skipped = ops.count - locked - notLocked
        #expect((locked, notLocked, skipped) == (63, 20, 2),
                "施錠が要る・要らない・呼ばないの数が \(locked)・\(notLocked)・\(skipped)（63・20・2 を期待）")
    }

    @Test func documentedLockMatchesTheCode() async throws {
        let fixture = try TestLibraryFixture(name: "G75Locked", bookCount: 3, locked: true, password: Self.password)
        defer { fixture.cleanup() }
        let lib = fixture.servedLibrary()
        #expect(lib.isLocked, "fixture の書庫が施錠されていない")
        let rowsBefore = try fixture.db.fetchAllBooks().map { "\($0.id):\($0.title)" }.sorted()
        #expect(rowsBefore.count == 3)

        let calls = CallCounter()
        let uuid = lib.uuid
        // 本専用の鍵の置き場は使い捨ての UserDefaults の区画（.shared に触らない）。施錠で止まるので発行は起きない。
        let temp = TemporaryDefaults("g75-lock-probe")
        defer { temp.remove() }
        let core = G65ServerFixture.core(
            viewerTokens: ViewerTokenStore(defaults: temp.defaults),
            libraries: [lib],
            onScanNowRequested: { _ in calls.hit("scanNow") },
            openLibrary: { _ in calls.hit("open"); return uuid },
            closeLibrary: { _ in calls.hit("close") },
            finderTagSyncStatus: { _ in calls.hit("finderTagsGet"); return FinderTagSyncStatusReply(field: nil, running: false, locked: true) },
            resyncFinderTags: { _ in calls.hit("finderTagsResync"); return FinderTagResyncReply(status: "locked") },
            setFinderTagSyncField: { _, _ in calls.hit("finderTagsPut"); return FinderTagSyncStatusReply(field: nil, running: false, locked: true) },
            renameFiles: { _, _ in calls.hit("renameFiles"); return nil })

        let ops = try OpenAPISpecReader.operations(in: OpenAPISpecReader.specText())
        try await core.buildApplication().test(.router) { client in
            for op in ops {
                let probe = Self.probe(for: op)
                if case .skipped = probe { continue }
                var headers: HTTPFields = [.authorization: "Bearer \(G65ServerFixture.adminToken)"]
                let text = Self.body(for: op, library: uuid)
                if text != nil { headers[.contentType] = "application/json" }
                let (status, lockedValue) = try await client.execute(
                    uri: G65ServerFixture.uri(for: op.path, library: uuid),
                    method: HTTPRequest.Method(rawValue: op.method)!,
                    headers: headers,
                    body: text.map { ByteBuffer(string: $0) }
                ) { r in (r.status, r.headers[Self.lockedHeader]) }
                switch probe {
                case .locked:
                    calls.hit("probe:locked")
                    #expect(status == .forbidden && lockedValue == "1",
                            "\(op.key): 文書は施錠を見る（x-stacknest-lock なし）が、鍵なしで \(status.code)・X-Library-Locked=\(lockedValue ?? "なし")（施錠を見ないなら x-stacknest-lock: none）")
                case .notLocked:
                    calls.hit("probe:notLocked")
                    // /local 以外の施錠を見ない道は、施錠と関係のない手前の 4xx（本文が空の 400・tier の 403 など）で止まってよい。
                    #expect(!(status == .forbidden && lockedValue != nil),
                            "\(op.key): 文書は施錠を見ない（x-stacknest-lock: none か書庫の道でない）が、鍵なしで施錠の 403")
                    // /local の受け口が無ければ 501 で止まり、施錠を見ないことを確かめたことにならない。
                    #expect(status != .notImplemented, "\(op.key): 受け口が無く 501 で止まった（fixture に足りない受け口がある）")
                case .skipped:
                    break
                }
            }
        }
        #expect(calls.count("probe:locked") > 0 && calls.count("probe:notLocked") > 0)
        // 施錠を見ない /local の 5 本は、それぞれ受け口まで届いた（1 回ずつ）。
        for name in ["open", "close", "finderTagsGet", "finderTagsPut", "finderTagsResync"] {
            #expect(calls.count(name) == 1, "\(name) の受け口が \(calls.count(name)) 回呼ばれた（1 回を期待）")
        }
        // 施錠が要る受け口は、施錠の門で止まって呼ばれない。
        #expect(calls.count("scanNow") == 0, "scan-now・import-existing が施錠を抜けて受け口まで届いた")
        #expect(calls.count("renameFiles") == 0, "rename-files が施錠を抜けて受け口まで届いた")
        // 偽の受け口も鍵なしの呼び出しも、配った書庫の行を変えていない（sha256 は -wal・-shm で揺れるので行で比べる）。
        let rowsAfter = try fixture.db.fetchAllBooks().map { "\($0.id):\($0.title)" }.sorted()
        #expect(rowsAfter == rowsBefore, "施錠の確かめが書庫の本を変えた")
        #expect(try fixture.db.getLibrarySetting(key: "lock_password_hash") != nil, "施錠の確かめが施錠を外した")
    }
}
