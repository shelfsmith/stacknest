// SPDX-License-Identifier: MIT
import Testing
import StackNestTestSupport
import Foundation
@testable import AppCore

@Suite("ServerPreferences (app-level server settings)")
struct ServerPreferencesTests {
    private func freshDefaults() -> TemporaryDefaults { TemporaryDefaults("test") }

    /// 未設定時はランダムポートを生成して確定する（デフォルト8723廃止）。詳細は ServerPortTests。
    @Test func portRandomizedWhenUnset() {
        let temp = freshDefaults()
        defer { temp.remove() }
        let d = temp.defaults
        let p = ServerPreferences.port(defaults: d)
        #expect((1024...65535).contains(p))
        #expect(p != 8723)
    }

    /// 範囲外の保存値はランダムポートに置き換わる（有効範囲内）。
    @Test func portFallsBackToRandomWhenOutOfRange() {
        let temp = freshDefaults()
        defer { temp.remove() }
        let d = temp.defaults
        d.set(70000, forKey: ServerPreferences.portKey)
        let p = ServerPreferences.port(defaults: d)
        #expect((1024...65535).contains(p))
    }

    /// 有効範囲のポートはそのまま返る。
    @Test func portRoundTripsWhenValid() {
        let temp = freshDefaults()
        defer { temp.remove() }
        let d = temp.defaults
        ServerPreferences.setPort(9001, defaults: d)
        #expect(ServerPreferences.port(defaults: d) == 9001)
    }

    /// トークンは初回アクセスで生成され、以後は安定（同じ値）。
    @Test func tokenIsGeneratedThenStable() {
        let temp = freshDefaults()
        defer { temp.remove() }
        let d = temp.defaults
        let t1 = ServerPreferences.token(defaults: d)
        #expect(!t1.isEmpty)
        let t2 = ServerPreferences.token(defaults: d)
        #expect(t1 == t2)
    }

    /// base64url 形式（+ / = を含まない）。
    @Test func tokenIsBase64URLSafe() {
        let temp = freshDefaults()
        defer { temp.remove() }
        let d = temp.defaults
        let t = ServerPreferences.token(defaults: d)
        #expect(!t.contains("+"))
        #expect(!t.contains("/"))
        #expect(!t.contains("="))
    }

    /// 再生成で値が変わる。
    @Test func regenerateChangesToken() {
        let temp = freshDefaults()
        defer { temp.remove() }
        let d = temp.defaults
        let t1 = ServerPreferences.token(defaults: d)
        let t2 = ServerPreferences.regenerateToken(defaults: d)
        #expect(t1 != t2)
        #expect(ServerPreferences.token(defaults: d) == t2)
    }

    /// 共有サーバでファイルの場所を指定する操作は、未設定なら許さない。設定すればその値を返す。
    @Test func preferenceDefaultsToFalse() {
        let temp = freshDefaults()
        defer { temp.remove() }
        let d = temp.defaults
        #expect(ServerPreferences.allowsRemotePathOperationsKey == "server_allow_path_operations")
        #expect(ServerPreferences.allowsRemotePathOperations(defaults: d) == false)
        ServerPreferences.setAllowsRemotePathOperations(true, defaults: d)
        #expect(ServerPreferences.allowsRemotePathOperations(defaults: d) == true)
        ServerPreferences.setAllowsRemotePathOperations(false, defaults: d)
        #expect(ServerPreferences.allowsRemotePathOperations(defaults: d) == false)
    }
}
