// SPDX-License-Identifier: MIT
import SwiftUI

/// 設定の説明を、画面に並べる代わりにマウスオーバーで出す印（ⓘ）。
/// 機能の説明にだけ使う。危険の注意・いまの状態・操作できない理由は、隠さず画面に出す。
struct HelpHint: View {
    let hint: Text

    init(_ hint: Text) { self.hint = hint }

    var body: some View {
        Image(systemName: "info.circle")
            .foregroundStyle(.secondary)
            .help(hint)
            .accessibilityLabel(hint)
    }
}

/// 後ろに ⓘ の付いた見出し。
struct HintedLabel: View {
    let title: Text
    let hint: Text

    init(_ title: Text, hint: Text) {
        self.title = title
        self.hint = hint
    }

    var body: some View {
        HStack(spacing: 5) {
            title
            HelpHint(hint)
        }
    }
}

/// 後ろに ⓘ の付いたスイッチ。読み上げでは、説明をスイッチの名前ではなくヒントにする。
struct HintedToggle: View {
    let title: Text
    let hint: Text
    @Binding var isOn: Bool

    init(_ title: Text, hint: Text, isOn: Binding<Bool>) {
        self.title = title
        self.hint = hint
        self._isOn = isOn
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 5) {
                title
                HelpHint(hint).accessibilityHidden(true)
            }
        }
        .accessibilityHint(hint)
    }
}
