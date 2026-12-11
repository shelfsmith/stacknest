// SPDX-License-Identifier: MIT
import Testing
import Foundation
import AppCore
@testable import StackNest

/// App テストハーネスのハング対策（`AppEnvironment.isRunningUnitTests`）のテスト。
///
/// **このテストが存在する理由**: App テストターゲットは `StackNest.app` 本体をテストホストとして
/// 起動するため、通常起動と同じ経路で起動時のライブラリ復元が動く。そこでモーダルが出ると
/// 閉じる者がいないためテストが永久に停止する（2026-07-31 に 28 分ハングを実測。停止位置は
/// `LibraryWindowContainer.confirmForceOpen` → `NSApplication.runModalForWindow:`）。
///
/// 対策として起動時復元と `confirmForceOpen` を `AppEnvironment.isRunningUnitTests` で
/// 抑止したが、**この判定が偽になればガードは丸ごと死んだコードになり、ハングは黙って戻る**。
/// 判定機構そのものがこの修正の急所なので、ここで固定する。
///
/// **このテストが落ちたら**: `XCTestConfigurationFilePath` が設定されない実行形態に変わったか、
/// テストバンドルの注入方式が変わった可能性がある。判定を直すまで App テストはいつ
/// ハングしてもおかしくない状態になる。
///
/// **なお、ハング自体は状態依存で常には再現しない**（復元対象の庫と、それを他インスタンスが
/// 保持しているかの組み合わせに依存する）。「テストが通ったからガードが効いている」とは
/// 言えないため、判定を直接固定するこの形にしている。
///
/// **注意（2026-07-31 実測）**: 判定の保険として `NSClassFromString("XCTestCase")` を
/// 評価したところ、**テストホストがクラッシュした**（swift-testing のみをリンクした
/// テストバンドルから XCTestCase に触れるため）。ここで XCTest 系の API に触れないこと。
///
/// **「ガードが配線されていること」を観察するテストは置いていない。** 一度は
/// `AppState.activeInstances` が空であることを assert する形で書いたが、ガードを外した状態でも
/// 通ってしまい（起動猶予を 2 秒待つ形にしても同じ）、**検出力がゼロであることを実測した**ため
/// 削除した。素通りするテストは、守っているつもりにさせる分だけ無いより悪い。
/// ここで固定できるのは判定機構までで、配線はコードを読んで担保する。
struct AppEnvironmentTests {
    /// テスト実行中は必ず真になること。偽ならガードが死んでいる。
    @Test func detectsThatItIsRunningUnderTests() {
        #expect(AppEnvironment.isRunningUnitTests)
    }

    /// 判定の根拠である環境変数が、このハーネスで実際に設定されていること。
    /// 上のテストと重複して見えるが、こちらが落ちれば原因が「判定の実装」ではなく
    /// 「実行環境の変化」であると切り分けられる。
    @Test func theHarnessSetsTheEnvironmentVariableWeRelyOn() {
        #expect(ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil)
    }
}

/// G31 Task 2 の回帰テスト ―― **テストホストがローカル制御サーバを立てていないこと**。
///
/// **このテストが存在する理由**: ガード（`StackNestAppDelegate.prepareLocalControlAtLaunch` の
/// `isRunningUnitTests` の判定）が外れても、**CI では何も落ちない**。症状が出るのは利用者の手元 ――
/// `xcodebuild test` がテストホストとして 2 個目の `StackNest.app` を起動し、稼働中の実アプリが握っている
/// ローカル制御ポートに bind できず**再採番して共有 UserDefaults を書き換える**ため、
/// 実アプリは旧ポートで listen したまま defaults だけが新ポートを指し、
/// **CLI と MCP が実アプリ再起動まで接続不能になる**（2026-08-08 実測: defaults 14830 /
/// 実リッスン 46729）。同じ段取りの中で「ローカルコントロールを許可」の既定の移行も走るので、
/// ガードが外れると作者の設定も書き換わる。壊れても気づきにくい類なので、ここで縛っておく。
///
/// 起動の判断は引数で受ける（使い捨ての controller と UserDefaults の suite）。本物の設定
/// （`.standard`）にも `LocalControlController.shared` にも触れずに、「有効でも起動しない」ことを見る。
@MainActor
@Suite("ローカル制御サーバはテストホストで起動しない（G31）")
struct LocalControlGuardTests {
    /// 使い捨ての controller。口は「有効」（`.full`）で、ポートも起動も偽物（本物の設定・ポートに触れない）。
    private func makeController(started: StartCounter) -> LocalControlController {
        let c = LocalControlController()
        c.endpointModeProvider = { .full }
        c.portProvider = { 50_901 }
        c.portRegenerator = { 50_902 }
        c.serverRunnerOverride = { _, _ in
            started.count += 1
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        }
        return c
    }

    @MainActor final class StartCounter { var count = 0 }
    @MainActor final class SeenValue { var recorded = false; var value: Bool? }

    /// 使い捨ての suite を作り、終わったらその suite だけを消す。
    private func withSuite(_ body: (UserDefaults) async throws -> Void) async rethrows {
        let name = "stacknest-test-launch-guard-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try await body(defaults)
    }

    @Test("ローカルコントロールが有効でも、テストホストでは起動しない")
    func localControlIsNotStartedInTestHost() async {
        // 前提: テストホストとして走っている（判定そのものが壊れたら気づけるように）。
        #expect(AppEnvironment.isRunningUnitTests)
        await withSuite { defaults in
            let started = StartCounter()
            let c = makeController(started: started)
            // 既定の引数（isRunningUnitTests）のまま呼ぶ。
            StackNestAppDelegate.prepareLocalControlAtLaunch(controller: c, defaults: defaults)
            #expect(c.isRunning == false)
            #expect(started.count == 0)
            // 移行も走らない。
            #expect(defaults.object(forKey: "local_automation_enabled") == nil)
        }
        // 本物の controller も起動していない。
        #expect(LocalControlController.shared.isRunning == false)
    }

    /// 対照: 試験のホストでなければ、同じ段取りで移行が済み、有効な口が起動する（上の試験が判定を見ていることの裏付け）。
    @Test("試験のホストでなければ、移行してから起動する")
    func localControlStartsOutsideTheTestHost() async throws {
        try await withSuite { defaults in
            let started = StartCounter()
            let c = makeController(started: started)
            // Record what the start step sees in the suite: the migrated value must already be there.
            let seenAtStart = SeenValue()
            c.endpointModeProvider = {
                if !seenAtStart.recorded {
                    seenAtStart.recorded = true
                    seenAtStart.value = defaults.object(forKey: "local_automation_enabled") as? Bool
                }
                return .full
            }
            StackNestAppDelegate.prepareLocalControlAtLaunch(controller: c, defaults: defaults,
                                                            isRunningUnitTests: false)
            #expect(seenAtStart.recorded)
            #expect(seenAtStart.value == false, "起動の段で移行後の値が見えている（移行が先）")
            #expect(c.isRunning)
            #expect(defaults.object(forKey: "local_automation_enabled") as? Bool == false)
            for _ in 0..<200 where started.count == 0 { try await Task.sleep(for: .milliseconds(5)) }
            #expect(started.count == 1)
            c.stop()
        }
    }
}
