// SPDX-License-Identifier: MIT
import AppKit
import SwiftUI
import Testing
@testable import StackNest

/// トークンの表示（既定は伏せ字）とコピーの試験。
/// 設定の値や一般のペーストボードには触れず、固定の文字列と試験用のペーストボードだけを使う。
@MainActor
@Suite("トークンの伏せ字とコピー")
struct ConcealedTokenTextTests {
    private static let mask = "••••••••"

    // MARK: - display

    @Test("伏せているときは、長さによらず同じ伏せ字になる")
    func concealedDisplayIsConstant() {
        #expect(ConcealedTokenText.display("abc", revealed: false) == Self.mask)
        #expect(ConcealedTokenText.display(String(repeating: "x", count: 100), revealed: false) == Self.mask)
    }

    @Test("表示中は元の文字列のまま")
    func revealedDisplayIsOriginal() {
        #expect(ConcealedTokenText.display("abc", revealed: true) == "abc")
    }

    // MARK: - アクセシビリティのラベル

    @Test("ボタンのラベルは、何を表示する・隠すのかを言う")
    func buttonLabelNamesTheToken() {
        #expect(ConcealedTokenText.buttonAccessibilityLabel(revealed: false) == "トークンを表示")
        #expect(ConcealedTokenText.buttonAccessibilityLabel(revealed: true) == "トークンを隠す")
    }

    @Test("伏せている文字には短いラベルを付け、表示中は中身をそのまま読ませる")
    func textLabelReplacesOnlyTheMask() {
        #expect(ConcealedTokenText.textAccessibilityLabel(revealed: false) == "トークンは非表示")
        #expect(ConcealedTokenText.textAccessibilityLabel(revealed: true) == nil)
    }

    // MARK: - TokenPasteboard

    @Test("コピーは、文字列と秘匿の印を同じ項目に載せる")
    func copyMarksItemAsConcealed() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("old", forType: .string)

        TokenPasteboard.copy("sample-token", to: pasteboard)

        let items = try #require(pasteboard.pasteboardItems)
        #expect(items.count == 1)
        let item = try #require(items.first)
        #expect(item.string(forType: .string) == "sample-token")
        #expect(item.types.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")))
    }

    // MARK: - View

    /// 画面に出さない窓に View を載せ、表示の状態を外から読み書きする。
    @MainActor
    private final class Harness {
        let window: NSWindow
        private let host: NSHostingView<AnyView>
        /// 載った View ごとの表示の状態（載った順）。
        private(set) var states: [Binding<Bool>] = []

        init(token: String) {
            host = NSHostingView(rootView: AnyView(EmptyView()))
            host.frame = NSRect(x: 0, y: 0, width: 400, height: 60)
            window = NSWindow(contentRect: host.frame, styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            show(token: token)
        }

        func show(token: String) {
            host.rootView = AnyView(ConcealedTokenText(token: token, onMount: { [weak self] in
                self?.states.append($0)
            }))
            host.layoutSubtreeIfNeeded()
        }
    }

    /// 条件が成り立つまで、メインの処理を進めながら待つ。
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// 既定で伏せていることを確かめてから、表示中にする。
    private func reveal(_ harness: Harness) async throws -> Binding<Bool> {
        #expect(await eventually { !harness.states.isEmpty })
        let state = try #require(harness.states.first)
        #expect(!state.wrappedValue)
        state.wrappedValue = true
        #expect(await eventually { state.wrappedValue })
        return state
    }

    @Test("トークンが変わったら伏せ直す")
    func newTokenIsConcealed() async throws {
        let harness = Harness(token: "sample-token")
        _ = try await reveal(harness)
        harness.show(token: "next-token")
        #expect(await eventually { harness.states.count == 2 })
        #expect(harness.states.last?.wrappedValue == false)
    }

    @Test("同じトークンで描き直しても、表示中のまま")
    func sameTokenStaysRevealed() async throws {
        let harness = Harness(token: "sample-token")
        let state = try await reveal(harness)
        harness.show(token: "sample-token")
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.states.count == 1)
        #expect(state.wrappedValue)
    }

    @Test("その窓が閉じる通知で伏せ直す。ほかの窓の通知では変わらない")
    func closingTheWindowConceals() async throws {
        let harness = Harness(token: "sample-token")
        let state = try await reveal(harness)

        let other = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: other)
        try await Task.sleep(for: .milliseconds(200))
        #expect(state.wrappedValue)

        // The view stays mounted after close(), as it can in the settings window.
        harness.window.close()
        #expect(await eventually { !state.wrappedValue })
        #expect(harness.states.count == 1)
    }
}
