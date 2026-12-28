// SPDX-License-Identifier: MIT
import SwiftUI

/// 設定の説明を、画面に並べる代わりにマウスオーバーで出す印（ⓘ）。
/// 機能の説明と、設定を切り替えるときの注意に使う。いまの状態と、確認なしで走るボタンの注意は、隠さず画面に出す。
struct HelpHint: View {
    let hint: Text

    init(_ hint: Text) { self.hint = hint }

    var body: some View {
        Image(systemName: "info.circle")
            .foregroundStyle(.secondary)
            .help(hint)
            .accessibilityLabel(Text("説明"))
            .accessibilityValue(hint)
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
            title.accessibilityHint(hint)
            HelpHint(hint).accessibilityHidden(true)
        }
    }
}

/// 後ろに ⓘ の付いた、Form の中のスイッチ。読み上げでは、説明をスイッチの名前ではなくヒントにする。
/// チェックボックスの形では、見出しを押すと切り替わるので `HintedCheckbox` を使う。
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

/// 後ろに ⓘ の付いたチェックボックス。ⓘ を押しても切り替わらないよう、見出しの外に置く。
struct HintedCheckbox: View {
    let title: Text
    let hint: Text
    @Binding var isOn: Bool

    init(_ title: Text, hint: Text, isOn: Binding<Bool>) {
        self.title = title
        self.hint = hint
        self._isOn = isOn
    }

    var body: some View {
        HStack(spacing: 5) {
            Toggle(isOn: $isOn) { title }
                .accessibilityHint(hint)
            HelpHint(hint).accessibilityHidden(true)
        }
    }
}

/// 見出しの後ろに ⓘ の付いた選択欄。読み上げは見出しのヒントを選択欄に引き継がないので、選択欄そのものにも付ける。
struct HintedPicker<Value: Hashable, Options: View>: View {
    let title: Text
    let hint: Text
    @Binding var selection: Value
    let options: Options

    init(_ title: Text, hint: Text, selection: Binding<Value>, @ViewBuilder options: () -> Options) {
        self.title = title
        self.hint = hint
        self._selection = selection
        self.options = options()
    }

    var body: some View {
        Picker(selection: $selection) {
            options
        } label: {
            HintedLabel(title, hint: hint)
        }
        .accessibilityHint(hint)
    }
}
