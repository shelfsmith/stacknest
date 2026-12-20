// SPDX-License-Identifier: MIT
import AppKit
import Foundation
import Testing
import WashiCore
import Washi
import EPUBAdapter
@testable import WashiEPUBAdapter

@Suite("G56-S2: 設定変更の後に同じ文へ戻る（G84: 再ページ割りの完了の通知で戻る）")
@MainActor
struct WashiRelandTests {
    /// 試験の台。`current` は Washi の `currentLocator` の代わり（最後に届けた報告の位置）。
    @MainActor
    private final class Harness {
        let host = WashiReaderHost()
        var navs: [EPUBLocator] = []
        var fetches = 0
        var current = EPUBLocator(spineIndex: 0)

        init() {
            // 補完の Task は台より長く生きうるので weak で握る。
            host.navigateReader = { [weak self] in self?.navs.append($0) }
            host.fetchAnchoredLocator = { [weak self] in   // 補完は付けない（文は復元の保護で載せる）
                self?.fetches += 1
                return EPUBLocator(spineIndex: 0)
            }
            host.currentReaderLocator = { [weak self] in self?.current ?? EPUBLocator(spineIndex: 0) }
        }

        /// 位置の報告（Washi の didMoveTo）。`current` も同じ位置にする。
        func report(_ spine: Int, _ progression: Double, idref: String? = "c2", page: Int = 1, count: Int = 5) {
            let locator = EPUBLocator(spineIndex: spine, progression: progression, idref: idref)
            current = locator
            host.readerView(host.reader, didMoveTo: locator, pageInItem: page, pageCountInItem: count)
        }

        /// 再ページ割りの完了の通知。Washi と同じくプロトコル越しに呼ぶ（既定の空の実装に落ちないことも確かめる）。
        func finish() {
            let delegate: any EPUBReaderViewDelegate = host
            delegate.readerViewDidFinishRepagination(host.reader)
        }

        /// 補完の Task を走らせ切る。
        func drain() async { for _ in 0..<10 { await Task.yield() } }
    }

    private struct LoadFailure: Error {}

    /// 初回 load 済みの状態を作り、アンカー付きの位置（c2 の 400 字目）を lastPublished に載せる。
    private func makeLoaded() -> Harness {
        let h = Harness()
        h.host.markLoadedForTesting()
        h.host.go(to: EPUBLocatorValue(spine: 2, progress: 0.5, cfi: "washi:t=400;idref=c2", engine: "washi"))
        h.navs.removeAll()
        h.report(2, 0.5, page: 3, count: 7)
        return h
    }

    // MARK: G84 — 完了の通知で戻る

    /// 文字サイズを変える → 同じ項目の報告ではまだ戻らない → 通知で控えた文へ戻る。
    @Test func fontScaleChangeRelandsOnRepaginationNotice() {
        let h = makeLoaded()
        h.host.fontScale = 1.4
        h.report(2, 0.47, page: 5, count: 11)   // 再ページ割りの報告（進行率で組み直した位置）
        #expect(h.navs.isEmpty)
        h.finish()
        #expect(h.navs.count == 1)
        #expect(h.navs.first?.textOffset == 400)
        #expect(h.navs.first?.idref == "c2")
        // 着地の報告では戻らない（戻るのは通知だけ）
        h.report(2, 0.5, page: 5, count: 11)
        #expect(h.navs.count == 1)
    }

    /// 通知が来なければ、同じ項目の報告が何度来ても戻らず、補完も呼ばない。
    @Test func noNoticeNoRelandAndNoFetch() async {
        let h = makeLoaded()
        await h.drain()
        h.fetches = 0
        h.host.fontScale = 1.4
        for p in [0.47, 0.48, 0.49] { h.report(2, p, page: 5, count: 11) }
        await h.drain()
        #expect(h.navs.isEmpty)
        #expect(h.fetches == 0)
    }

    /// 別の項目の報告の後の通知では戻らない（控えは報告で捨てる）。
    @Test func otherItemReportThenNoticeDoesNotReland() {
        let h = makeLoaded()
        h.host.fontScale = 1.4
        h.report(4, 0.1, idref: "c4", page: 0, count: 6)
        h.finish()
        #expect(h.navs.isEmpty)
        // 控えは捨てられている: 後から元の項目の報告と通知が来ても戻らない
        h.report(2, 0.47, page: 5, count: 11)
        h.finish()
        #expect(h.navs.isEmpty)
    }

    /// `didFailWith` の後の通知では戻らない（失敗では通知が届かないので、控えを捨てる）。
    @Test func failureDropsTarget() {
        let h = makeLoaded()
        h.host.fontScale = 1.4
        h.host.readerView(h.host.reader, didFailWith: LoadFailure())
        h.report(2, 0.47, page: 5, count: 11)
        h.finish()
        #expect(h.navs.isEmpty)
    }

    /// 控えが無い通知は何もしない（開いた直後の大きさを当てる再ページ割りの通知など）。
    @Test func noticeWithoutTargetDoesNothing() {
        let h = makeLoaded()
        h.finish()
        h.report(2, 0.47, page: 5, count: 11)
        h.finish()
        #expect(h.navs.isEmpty)
    }

    /// 通知のときに今の位置（Washi の currentLocator）が別の項目なら戻らず、控えも捨てる。
    @Test func noticeWithOtherCurrentItemDoesNotReland() {
        let h = makeLoaded()
        h.host.fontScale = 1.4
        h.report(2, 0.47, page: 5, count: 11)
        h.current = EPUBLocator(spineIndex: 3, progression: 0, idref: "c3")
        h.finish()
        #expect(h.navs.isEmpty)
        h.current = EPUBLocator(spineIndex: 2, progression: 0.47, idref: "c2")
        h.finish()
        #expect(h.navs.isEmpty)
    }

    /// 通知のときの今の位置は、最後の報告ではなく currentLocator を読む: 最後の報告が控えと同じ項目でも、
    /// currentLocator の idref が食い違えば戻らない（最後の報告を読む実装なら戻ってしまう）。
    @Test func noticeReadsCurrentLocator() {
        let h = makeLoaded()
        h.host.fontScale = 1.4
        h.report(2, 0.47, page: 5, count: 11)   // 最後の報告は c2（控えと同じ項目）
        h.current = EPUBLocator(spineIndex: 2, progression: 0.47, idref: "c9")
        h.finish()
        #expect(h.navs.isEmpty)
    }

    /// 通知で戻った後も控えは残り、次の通知（繰り越しの再ページ割り・隠して戻す・窓の大きさ）でも同じ文へ戻る。
    @Test func targetSurvivesNoticeAndNextNoticeRelandsAgain() {
        let h = makeLoaded()
        h.host.fontScale = 1.4
        h.report(2, 0.47, page: 5, count: 11)
        h.finish()
        h.report(2, 0.5, page: 5, count: 11)     // 戻った先の着地
        h.report(2, 0.44, page: 6, count: 13)    // 後の再ページ割りの報告（利用者は動いていない）
        h.finish()
        #expect(h.navs.count == 2)
        #expect(h.navs.map(\.textOffset) == [400, 400])
        #expect(h.navs.map(\.idref) == ["c2", "c2"])
    }

    /// 1 回の adjustFontScale(by:) は host と Washi（didChangeFontScale）の両方から控えを求めるが、控えは 1 つ。
    /// 通知が 2 回来ても 2 回とも同じ文へ戻る（害が無い）。
    @Test func singleAdjustThenTwoNoticesBothRelandToSameSentence() {
        let h = makeLoaded()
        h.host.adjustFontScale(by: 0.1)
        h.report(2, 0.47, page: 5, count: 11)
        h.finish()
        h.finish()
        #expect(h.navs.count == 2)
        #expect(h.navs.map(\.textOffset) == [400, 400])
    }

    /// 控えがある間の報告は補完しない。利用者の操作で控えを捨てた後の報告は補完する。
    @Test func heldTargetSuppressesFetchUntilUserAction() async {
        let h = makeLoaded()
        await h.drain()
        h.fetches = 0
        h.host.fontScale = 1.4
        h.report(2, 0.47, page: 5, count: 11)
        await h.drain()
        #expect(h.fetches == 0)
        h.host.userDidScrollWheel()
        h.report(2, 0.44, page: 6, count: 13)   // ページ数が変わった報告（§10 の移動の判定には当たらない）
        await h.drain()
        #expect(h.fetches == 1)
    }

    /// 戻った後の着地・後の報告も、控えがある間は補完しない。利用者が動いた後の報告は補完する（対照）。
    @Test func relandingLandingDoesNotFetch() async {
        let h = makeLoaded()
        await h.drain()
        h.fetches = 0
        h.host.fontScale = 1.4
        h.report(2, 0.47, page: 5, count: 11)
        h.finish()
        #expect(h.navs.count == 1)
        h.report(2, 0.5, page: 5, count: 11)
        h.report(2, 0.55, page: 5, count: 11)
        await h.drain()
        #expect(h.fetches == 0)
        h.host.goForward()
        h.report(2, 0.44, page: 6, count: 13)   // ページ数が変わった報告（§10 の移動の判定には当たらない）
        await h.drain()
        #expect(h.fetches == 1)
    }

    /// 戻った後に、利用者の操作・外からの go(to:)・別の項目の報告・失敗があれば、次の通知では戻らない。
    @Test func dropAfterRelandStopsLaterNotices() {
        for drop in 0..<14 {
            let h = makeLoaded()
            h.host.fontScale = 1.4
            h.report(2, 0.47, page: 5, count: 11)
            h.finish()
            #expect(h.navs.count == 1, "drop \(drop)")
            h.report(2, 0.5, page: 5, count: 11)   // 着地
            switch drop {
            case 0: h.host.goForward()
            case 1: _ = h.host.readerView(h.host.reader, didClick: Self.click)
            case 2: _ = h.host.readerView(h.host.reader, shouldFollowInternalLink: Self.link)
            case 3: h.host.userDidScrollWheel()
            case 4: h.host.goToBookEnd()
            case 5: h.host.go(to: EPUBLocatorValue(spine: 2, progress: 0.9, cfi: "washi:t=900;idref=c2", engine: "washi"))
            case 6: h.report(4, 0.1, idref: "c4", page: 0, count: 6)
            case 7: h.host.readerView(h.host.reader, didFailWith: LoadFailure())
            case 8: h.host.goBackward()
            case 9: h.host.pageLeft()
            case 10: h.host.pageRight()
            case 11: h.host.goToBookStart()
            case 12: h.host.go(toGlobalPage: 3)
            default: h.host.tearDown()
            }
            // ページ数が変わった報告（§10 の移動の判定には当たらない）。捨てるのは試す操作だけにする
            h.report(2, 0.44, page: 6, count: 13)
            h.finish()
            #expect(h.navs.count == 1, "drop \(drop)")
        }
    }

    // MARK: 控える場面・控えない場面

    @Test func sameValueDoesNotCapture() {
        let h = makeLoaded()
        h.host.fontScale = h.host.fontScale
        h.host.columnMode = h.host.columnMode
        h.report(2, 0.6, page: 4, count: 7)
        h.finish()
        #expect(h.navs.isEmpty)
    }

    @Test func columnModeAndResetAndPinchCapture() {
        for change in [0, 1, 2] {
            let h = makeLoaded()
            switch change {
            case 0: h.host.columnMode = .double
            case 1: h.host.reader.settings.fontScale = 1.3; h.host.resetFontScale()
            default: h.host.readerView(h.host.reader, didChangeFontScale: 1.2)
            }
            h.report(2, 0.45, page: 2, count: 5)
            h.finish()
            #expect(h.navs.count == 1, "change \(change)")
        }
    }

    @Test func noAnchorNoReland() {
        let h = Harness()
        h.host.markLoadedForTesting()
        h.report(1, 0.2, idref: nil, page: 0, count: 3)
        h.host.fontScale = 1.4
        h.report(1, 0.25, idref: nil, page: 1, count: 5)
        h.finish()
        #expect(h.navs.isEmpty)
    }

    @Test func beforeLoadNoCapture() {
        let h = Harness()
        h.host.fontScale = 1.4   // 窓が復元値を当てる経路（load 前）
        h.report(0, 0, idref: nil, page: 0, count: 1)
        h.finish()
        #expect(h.navs.isEmpty)
    }

    /// 同じ spine でも idref が両方あって食い違えば戻らない。
    @Test func idrefMismatchDropsTarget() {
        let h = makeLoaded()
        h.host.fontScale = 1.4
        h.report(2, 0.47, idref: "other", page: 5, count: 11)
        h.finish()
        #expect(h.navs.isEmpty)
    }

    /// 上限で adjustFontScale(by: +) しても Washi は変えない（報告も出ない）ので、控えない。
    @Test func adjustAtUpperLimitDoesNotCapture() {
        let h = makeLoaded()
        h.host.reader.settings.fontScale = EPUBReaderView.fontScaleRange.upperBound
        h.host.adjustFontScale(by: 0.1)
        h.report(2, 0.6, page: 4, count: 7)
        h.finish()
        #expect(h.navs.isEmpty)
    }

    /// 範囲の内側なら adjustFontScale は控える（上の否定の対照）。
    @Test func adjustInsideRangeCaptures() {
        let h = makeLoaded()
        h.host.adjustFontScale(by: 0.1)
        h.report(2, 0.47, page: 5, count: 11)
        h.finish()
        #expect(h.navs.count == 1)
    }

    /// tearDown は控えを消す。
    @Test func tearDownClearsTarget() {
        let h = makeLoaded()
        h.host.fontScale = 1.4
        h.host.tearDown()
        h.report(2, 0.47, page: 5, count: 11)
        h.finish()
        #expect(h.navs.isEmpty)
    }

    // MARK: 大きさの変化（G56）

    /// 全画面で開く: 復元の保護が張られている（まだ動いていない）間の大きさの変化は、同じ文へ戻す。
    @Test func resizeWhileGuardedRelands() {
        let h = makeLoaded()
        h.host.view.setFrameSize(NSSize(width: 800, height: 600))
        h.host.view.setFrameSize(NSSize(width: 1440, height: 900))
        h.report(2, 0.41, page: 2, count: 5)
        h.finish()
        #expect(h.navs.count == 1)
        #expect(h.navs.first?.textOffset == 400)
    }

    /// 同じ大きさ・0 の大きさでは控えない。
    @Test func unchangedOrZeroSizeDoesNotCapture() {
        let h = makeLoaded()
        h.host.view.setFrameSize(NSSize(width: 800, height: 600))
        h.host.view.setFrameSize(NSSize(width: 800, height: 600))
        h.host.view.setFrameSize(.zero)
        h.report(2, 0.41, page: 2, count: 5)
        h.finish()
        #expect(h.navs.isEmpty)
    }

    /// 利用者が動いた後の大きさの変化（読書中のドラッグ）は対象外（spec §2.4）。
    @Test func resizeAfterUserMoveDoesNotReland() {
        for move in [0, 1, 2, 3, 4, 5, 6] {
            let h = makeLoaded()
            h.host.view.setFrameSize(NSSize(width: 800, height: 600))
            switch move {
            case 0: h.host.goForward()
            case 1: h.host.goBackward()
            case 2: h.host.pageLeft()
            case 3: h.host.pageRight()
            case 4: h.host.goToBookStart()
            case 5: h.host.goToBookEnd()
            default: h.host.go(toGlobalPage: 3)
            }
            h.host.view.setFrameSize(NSSize(width: 1440, height: 900))
            h.report(2, 0.41, page: 2, count: 5)
            h.finish()
            #expect(h.navs.isEmpty, "move \(move)")
        }
    }

    /// 報告で保護が外れた（動いた）後の大きさの変化も対象外。
    @Test func resizeAfterReportedMoveDoesNotReland() {
        let h = makeLoaded()
        h.report(2, 0.6, page: 4, count: 7)
        h.host.view.setFrameSize(NSSize(width: 800, height: 600))
        h.host.view.setFrameSize(NSSize(width: 1440, height: 900))
        h.report(2, 0.55, page: 2, count: 5)
        h.finish()
        #expect(h.navs.isEmpty)
    }

    /// load 前の大きさの変化では控えない。
    @Test func resizeBeforeLoadDoesNotReland() {
        let h = Harness()
        h.host.go(to: EPUBLocatorValue(spine: 2, progress: 0.5, cfi: "washi:t=400;idref=c2", engine: "washi"))
        h.host.view.setFrameSize(NSSize(width: 800, height: 600))
        h.host.view.setFrameSize(NSSize(width: 1440, height: 900))
        h.report(2, 0.5, page: 2, count: 5)
        h.finish()
        #expect(h.navs.isEmpty)
    }

    // MARK: Washi 1.24.0 — 着地の後の同じ位置の再報告

    /// 1.24.0 は着地の後に同じ位置を再報告しうる。再報告で保護が外れると、続く全画面化で
    /// 同じ文へ戻れない。戻った先の着地の再報告でも、もう一度戻ったり保護を外したりしない。
    @Test func landingReReportKeepsTheGuardForResize() {
        let h = makeLoaded()   // 着地 (2, 0.5) は報告済み
        h.report(2, 0.5, page: 3, count: 7)   // 着地の後の再報告（同じ位置）
        #expect(h.navs.isEmpty)
        #expect(h.host.lastPublished?.textOffset == 400)
        // 保護は残っている: 大きさの変化で控え、再ページ割りの通知で同じ文へ戻る
        h.host.view.setFrameSize(NSSize(width: 800, height: 600))
        h.host.view.setFrameSize(NSSize(width: 1440, height: 900))
        h.report(2, 0.41, page: 2, count: 5)
        h.finish()
        #expect(h.navs.count == 1)
        #expect(h.navs.first?.textOffset == 400)
        // 戻った先の着地と、その再報告
        for _ in 0..<2 { h.report(2, 0.45, page: 2, count: 5) }
        #expect(h.navs.count == 1)
        #expect(h.host.lastPublished?.textOffset == 400)
        #expect(h.host.lastPublished?.progression == 0.45)
    }

    // MARK: 利用者の操作（Washi が内部で処理する入力を含む）で控えを捨てる

    private static let click = EPUBClickEvent(x: 0.95, y: 0.5, locationInView: CGPoint(x: 760, y: 300),
                                              button: 0, shift: false, option: false, control: false, command: false)
    private static let link = EPUBInternalLink(href: "c2.xhtml#n1", containerPath: "OEBPS/c2.xhtml", fragment: "n1",
                                               targetSpineIndex: 2, epubType: nil, role: nil, isNoteReference: false,
                                               hasBacklink: false, targetEpubType: nil, anchorRect: nil)

    /// ページ送り（host のメソッド）の後の通知では戻らない。
    @Test func userMoveCancels() {
        let h = makeLoaded()
        h.host.fontScale = 1.4
        h.host.goForward()
        h.report(2, 0.6, page: 6, count: 11)
        h.finish()
        #expect(h.navs.isEmpty)
    }

    /// 再ページ割りの待ちの間にページ面をクリック（端タップのページ送り）したら、通知で戻らない。
    @Test func clickDuringRepaginationCancelsReland() {
        let h = makeLoaded()
        h.host.fontScale = 1.4
        let handled = h.host.readerView(h.host.reader, didClick: Self.click)
        #expect(handled == false)   // Washi の既定（端タップのページ送り）を残す
        h.report(2, 0.6, page: 6, count: 11)
        h.finish()
        #expect(h.navs.isEmpty)
    }

    /// 同じ章の中のリンクを辿ったら、通知で戻らない。
    @Test func internalLinkDuringRepaginationCancelsReland() {
        let h = makeLoaded()
        h.host.fontScale = 1.4
        let follows = h.host.readerView(h.host.reader, shouldFollowInternalLink: Self.link)
        #expect(follows == true)   // 既定どおり辿る
        h.report(2, 0.8, page: 8, count: 11)
        h.finish()
        #expect(h.navs.isEmpty)
    }

    /// ホイール（トラックパッド）でページが送られたら、通知で戻らない。
    @Test func wheelDuringRepaginationCancelsReland() {
        let h = makeLoaded()
        h.host.fontScale = 1.4
        h.host.userDidScrollWheel()
        h.report(2, 0.6, page: 6, count: 11)
        h.finish()
        #expect(h.navs.isEmpty)
    }

    // MARK: G84 §10 — host を通らない移動（ページ数が同じまま別のページ）

    /// 控えがある間に、同じ項目でページ数が同じまま別のページの報告（VoiceOver・ドラッグ選択の自動スクロール
    /// など）が来たら、利用者の移動とみなす: 通知で戻らず、その報告も次の報告も補完する。
    @Test func sameCountOtherPageReportDropsTarget() async {
        let h = makeLoaded()
        await h.drain()
        h.fetches = 0
        h.host.fontScale = 1.4
        h.report(2, 0.47, page: 5, count: 11)   // 再ページ割りの報告（ページ数が変わった）
        await h.drain()
        #expect(h.fetches == 0)
        h.report(2, 0.55, page: 6, count: 11)   // host を通らない移動
        await h.drain()
        #expect(h.fetches == 1)
        h.finish()
        #expect(h.navs.isEmpty)
        h.report(2, 0.6, page: 7, count: 11)
        await h.drain()
        #expect(h.fetches == 2)
    }

    /// ページ数が変わった報告（続く再ページ割り）は移動ではない: 控えを残し、通知で戻る。
    @Test func changedCountReportKeepsTarget() {
        let h = makeLoaded()
        h.host.fontScale = 1.4
        h.report(2, 0.47, page: 5, count: 11)
        h.report(2, 0.44, page: 6, count: 13)
        h.finish()
        #expect(h.navs.count == 1)
        #expect(h.navs.first?.textOffset == 400)
    }

    /// 自分で戻した着地は、ページ数が同じで別のページでも控えを残す。その後の同じページ数の別のページは移動。
    @Test func ownRelandLandingOnOtherPageKeepsTarget() {
        let h = makeLoaded()
        h.host.fontScale = 1.4
        h.report(2, 0.47, page: 5, count: 11)
        h.finish()
        h.report(2, 0.5, page: 6, count: 11)    // 戻した着地（別のページ・同じページ数）
        h.finish()
        #expect(h.navs.count == 2)
        h.report(2, 0.5, page: 6, count: 11)    // 2 回目に戻した着地（同じページ）
        h.report(2, 0.6, page: 7, count: 11)    // その後の移動
        h.finish()
        #expect(h.navs.count == 2)
    }

    /// 2 回続けて変えた後に利用者が動いたら、どの通知でも戻らない。
    @Test func userActionAfterSecondChangeDropsTarget() {
        let h = makeLoaded()
        h.host.fontScale = 1.2
        h.host.fontScale = 1.4
        h.host.userDidScrollWheel()
        h.report(2, 0.6, page: 6, count: 11)
        h.finish()
        h.finish()
        #expect(h.navs.isEmpty)
    }

    /// ページを送らないホイールでは復元の保護を外さない（同じ鍵の報告は復元のアンカーを保つ）。
    @Test func wheelWithoutCaptureKeepsRestoredGuard() {
        let h = makeLoaded()
        h.host.userDidScrollWheel()
        h.report(2, 0.5, page: 3, count: 7)
        #expect(h.navs.isEmpty)
        #expect(h.host.lastPublished?.textOffset == 400)
        #expect(h.host.lastPublished?.idref == "c2")
    }
}
