// SPDX-License-Identifier: MIT
import Testing
import StackNestL10n
@testable import StackNestCLI

/// 0.18.1 の Codex レビュー: `watch scan-now`・`watch import-existing` は `--json` のとき人向けの文を出さない
/// （サーバは本文の無い応答を返すので、`set` と同じく何も出さない）。
@Suite("CLI watch scan-now / import-existing respect --json")
struct WatchCommandJSONOutputTests {
    @Test("scan-now: --json では何も出さず、人向けでは確認の文を出す")
    func scanNow() {
        L10nLang.$requestOverride.withValue(.ja) {
            #expect(WatchScanNow.doneMessage(json: true) == nil)
            #expect(WatchScanNow.doneMessage(json: false) == "監視フォルダのスキャンを頼みました")
        }
    }

    @Test("import-existing: --json では何も出さず、人向けでは folder を添えた確認の文を出す")
    func importExisting() {
        L10nLang.$requestOverride.withValue(.ja) {
            #expect(WatchImportExisting.doneMessage(folderID: "F1", json: true) == nil)
            #expect(WatchImportExisting.doneMessage(folderID: "F1", json: false) == "監視フォルダの取り込み直しを頼みました (folder=F1)")
        }
    }
}
