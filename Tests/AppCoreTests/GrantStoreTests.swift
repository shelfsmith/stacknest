// SPDX-License-Identifier: MIT
import Testing
import StackNestTestSupport
import Foundation
import LibraryServerAPI
@testable import AppCore

@Suite("GrantStore", .serialized)
struct GrantStoreTests {
    private func suite() -> TemporaryDefaults { TemporaryDefaults("grant") }

    /// トークン再生成・編集トークン無効化が既定グラントへ反映され旧トークンが失効する（rotation 修復）。
    @Test func syncDefaultGrantsRotatesAndRevokes() {
        let temp = suite()
        defer { temp.remove() }
        let d = temp.defaults
        GrantStore.migrateIfNeeded(readToken: "R-old", editToken: "W-old", defaults: d)
        // R トークン再生成 → 旧 R 失効・新 R 有効
        GrantStore.syncDefaultGrants(readToken: "R-new", editToken: "W-old", defaults: d)
        #expect(GrantStore.find(token: "R-old", defaults: d) == nil)
        #expect(GrantStore.find(token: "R-new", defaults: d)?.tier == .read)
        // 編集トークン無効化 → default-edit 消滅（W 失効）
        GrantStore.syncDefaultGrants(readToken: "R-new", editToken: nil, defaults: d)
        #expect(GrantStore.find(token: "W-old", defaults: d) == nil)
        #expect(GrantStore.list(defaults: d).contains { $0.id == "default-edit" } == false)
        // 編集トークン再生成 → default-edit 復活
        GrantStore.syncDefaultGrants(readToken: "R-new", editToken: "W-new", defaults: d)
        #expect(GrantStore.find(token: "W-new", defaults: d)?.tier == .edit)
        // カスタムグラントは不変
        GrantStore.add(Grant(id: "fam", label: "家族", token: "FAM", tier: .read, scope: .libraries(["A"]), createdAt: Date(timeIntervalSince1970: 0)), defaults: d)
        GrantStore.syncDefaultGrants(readToken: "R-new2", editToken: "W-new", defaults: d)
        #expect(GrantStore.find(token: "FAM", defaults: d)?.id == "fam")
    }

    @Test func addFindDelete() {
        let temp = suite()
        defer { temp.remove() }
        let d = temp.defaults
        let g = Grant(id: "g1", label: "家族", token: "T1", tier: .read, scope: .libraries(["A"]), createdAt: Date(timeIntervalSince1970: 0))
        GrantStore.add(g, defaults: d)
        #expect(GrantStore.find(token: "T1", defaults: d)?.id == "g1")
        #expect(GrantStore.list(defaults: d).count == 1)
        GrantStore.delete(id: "g1", defaults: d)
        #expect(GrantStore.find(token: "T1", defaults: d) == nil)
    }
    @Test func scopeAllows() {
        #expect(GrantScope.all.allows("X"))
        #expect(GrantScope.libraries(["A"]).allows("A"))
        #expect(!GrantScope.libraries(["A"]).allows("B"))
    }
    @Test func migrateCreatesDefaultsOnce() {
        let temp = suite()
        defer { temp.remove() }
        let d = temp.defaults
        GrantStore.migrateIfNeeded(readToken: "R", editToken: "W", defaults: d)
        #expect(GrantStore.list(defaults: d).count == 2)
        GrantStore.migrateIfNeeded(readToken: "R", editToken: "W", defaults: d)
        #expect(GrantStore.list(defaults: d).count == 2)
        #expect(GrantStore.find(token: "R", defaults: d)?.tier == .read)
        #expect(GrantStore.find(token: "W", defaults: d)?.tier == .edit)
        #expect(GrantStore.find(token: "R", defaults: d)?.scope == .all)
    }
    /// C-③b-2: 全トークン削除後に再起動しても既定トークンが復活しない（一度きりマーカー）。
    @Test func migrateDoesNotReviveAfterFullDelete() {
        let temp = suite()
        defer { temp.remove() }
        let d = temp.defaults
        GrantStore.migrateIfNeeded(readToken: "R", editToken: "W", defaults: d)
        #expect(GrantStore.list(defaults: d).count == 2)
        // ユーザーが全共有トークンを削除
        GrantStore.delete(id: "default-read", defaults: d)
        GrantStore.delete(id: "default-edit", defaults: d)
        #expect(GrantStore.list(defaults: d).isEmpty)
        // 再起動相当で migrateIfNeeded 再呼び出し → 復活しない
        GrantStore.migrateIfNeeded(readToken: "R", editToken: "W", defaults: d)
        #expect(GrantStore.list(defaults: d).isEmpty)
    }

    /// C-③b-2: 既存インストール（grant 既存・マーカー未設定）は種まきせずマーカーだけ立てる。
    @Test func migrateSkipsSeedWhenGrantsExist() {
        let temp = suite()
        defer { temp.remove() }
        let d = temp.defaults
        GrantStore.add(Grant(id: "custom", label: "c", token: "T", tier: .read, scope: .all, createdAt: Date(timeIntervalSince1970: 0)), defaults: d)
        GrantStore.migrateIfNeeded(readToken: "R", editToken: "W", defaults: d)
        #expect(GrantStore.list(defaults: d).count == 1)                    // custom のみ・default は作らない
        #expect(GrantStore.find(token: "R", defaults: d) == nil)
        // 以後も再種まきしない
        GrantStore.delete(id: "custom", defaults: d)
        GrantStore.migrateIfNeeded(readToken: "R", editToken: "W", defaults: d)
        #expect(GrantStore.list(defaults: d).isEmpty)
    }

    @Test func grantScopeCodableRoundTrip() throws {
        for s in [GrantScope.all, .libraries(["A","B"])] {
            let back = try JSONDecoder().decode(GrantScope.self, from: JSONEncoder().encode(s))
            #expect(back == s)
        }
    }

    /// 回帰: 全書庫の grant は `"scope":{}` で保存され、そのまま読み戻せる。
    @Test func storedAllLibrariesGrantLoads() throws {
        let temp = suite()
        defer { temp.remove() }
        let d = temp.defaults
        GrantStore.add(Grant(id: "all", label: "all", token: "TA", tier: .read, scope: .all,
                             createdAt: Date(timeIntervalSince1970: 0)), defaults: d)
        let stored = try #require(d.data(forKey: GrantStore.key))
        #expect(String(decoding: stored, as: UTF8.self).contains(#""scope":{}"#))
        #expect(GrantStore.list(defaults: d).first?.scope == .all)
    }
}
