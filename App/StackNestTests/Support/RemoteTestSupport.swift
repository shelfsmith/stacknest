// SPDX-License-Identifier: MIT
import AppCore

extension RemoteBrowsePreferences {
    /// 試験用の使い捨ての保存先。呼ぶたびに別の領域になり、アプリの設定の領域には書かない。
    /// 残った plist は試験の後に `Scripts/sweep-test-defaults.sh` が消す。
    static func temporary() -> RemoteBrowsePreferences {
        RemoteBrowsePreferences(defaults: TemporaryDefaults("RemoteBrowse").defaults)
    }
}
