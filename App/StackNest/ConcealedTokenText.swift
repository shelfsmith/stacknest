// SPDX-License-Identifier: MIT
import AppKit
import SwiftUI

/// トークンを既定で伏せて表示し、横の「表示」「隠す」で切り替える部品。
/// 表示中かどうかは保存しない。View が消えたとき・窓が閉じたとき・トークンが変わったときに伏せ直す。
struct ConcealedTokenText: View {
    private let token: String
    private let font: Font
    private let onMount: ((Binding<Bool>) -> Void)?

    /// `font` はトークンの文字の書体。ボタンの文字は、周りの書体に従う。
    init(token: String, font: Font = .caption.monospaced()) {
        self.init(token: token, font: font, onMount: nil)
    }

    /// `onMount` は、載ったときに表示の状態を受け取る（試験用）。
    init(token: String, font: Font = .caption.monospaced(), onMount: ((Binding<Bool>) -> Void)?) {
        self.token = token
        self.font = font
        self.onMount = onMount
    }

    /// 画面に出す文字列。伏せ字の長さは、トークンの長さによらない。
    static func display(_ token: String, revealed: Bool) -> String {
        revealed ? token : "••••••••"
    }

    var body: some View {
        // The state lives in the inner view, so a new identity discards it when the token changes.
        RevealableTokenText(token: token, font: font, onMount: onMount)
            .id(token)
    }
}

private struct RevealableTokenText: View {
    let token: String
    let font: Font
    let onMount: ((Binding<Bool>) -> Void)?
    @State private var isRevealed = false
    @State private var host = HostWindow()

    /// 載っている窓。描画には使わないので、変わっても描き直さない入れ物に持つ。
    @MainActor
    private final class HostWindow {
        weak var window: NSWindow?
    }

    var body: some View {
        HStack(spacing: 8) {
            tokenText
                .font(font)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.secondary)
            Button(isRevealed
                   ? String(localized: "token.action.hide", defaultValue: "隠す")
                   : String(localized: "token.action.show", defaultValue: "表示")) {
                isRevealed.toggle()
            }
        }
        .background(WindowAccessor { [host] in host.window = $0 })
        .onAppear { onMount?($isRevealed) }
        .onDisappear { isRevealed = false }
        // The settings window can keep its views after it closes, so onDisappear alone is not enough.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            guard let closing = note.object as? NSWindow, closing === host.window else { return }
            isRevealed = false
        }
    }

    @ViewBuilder
    private var tokenText: some View {
        let text = Text(verbatim: ConcealedTokenText.display(token, revealed: isRevealed))
        if isRevealed {
            text.textSelection(.enabled)
        } else {
            text
        }
    }
}

/// トークンをペーストボードへ書く。
enum TokenPasteboard {
    /// 文字列と同じ項目に `org.nspasteboard.ConcealedType` を載せる。この慣習に従うクリップボード履歴の
    /// アプリは、その項目を履歴に残さない。貼り付けられる文字列は変わらない。
    @MainActor
    static func copy(_ token: String, to pasteboard: NSPasteboard = .general) {
        let item = NSPasteboardItem()
        item.setString(token, forType: .string)
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
    }
}
