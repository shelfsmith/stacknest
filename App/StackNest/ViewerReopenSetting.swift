// SPDX-License-Identifier: MIT
import AppCore
import Foundation

/// 設定「外部ビューアからの開き直しを許可する」と「前に渡した本を開き直せないようにする」の処理。
///
/// 試験が本物の設定に書かないよう、`settings` と `defaults` に既定値を付けない。
@MainActor
struct ViewerReopenSetting {
    let settings: ViewerSettings
    /// 券の秘密の置き場。
    let defaults: UserDefaults

    /// 開き直しは参照ファイルで渡す仕組みを使うので、同期がオンのときだけ変えられる。
    var canChangeAllowed: Bool { settings.syncsReadingPositionWithExternalViewer }

    /// 同期と開き直しの両方がオンのときだけ、これまでの券を無効にできる。
    var canInvalidateTickets: Bool { settings.acceptsViewerReopen }

    /// 許可を切り替える。オフにしても秘密は残すので、オンに戻せば前の券がまた使える。
    func setAllowed(_ allowed: Bool) {
        // Create the secret first, so that tickets can be made as soon as the setting is on.
        if allowed { ServerPreferences.ensureViewerReopenSecret(defaults: defaults) }
        settings.allowsReopenFromExternalViewer = allowed
    }

    /// 秘密を作り直す。前の券はどれも通らなくなり、次に渡す本から新しい券が付く。
    func invalidateTickets() {
        ServerPreferences.regenerateViewerReopenSecret(defaults: defaults)
    }
}
