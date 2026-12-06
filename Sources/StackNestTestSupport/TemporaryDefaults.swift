// SPDX-License-Identifier: MIT
import Foundation

/// 試験用の使い捨ての `UserDefaults`。suite 名は `stacknest-test.<label>.<UUID>` で、別の試験の suite と重ならない。
///
/// `remove()` は領域を消し、`~/Library/Preferences/<suiteName>.plist` も消す。`cfprefsd` が消した plist を
/// 後から書き戻すことは防ぎきれないので（spec §4.5）、残りは試験の後に `Scripts/sweep-test-defaults.sh` が消す。
public final class TemporaryDefaults: @unchecked Sendable {
    /// 試験が作る suite の接頭辞。掃除のスクリプトはこの接頭辞の plist だけを消す。
    public static let prefix = "stacknest-test."

    public let suiteName: String
    public let defaults: UserDefaults

    public init(_ label: String) {
        let name = "\(Self.prefix)\(label).\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: name) else {
            preconditionFailure("UserDefaults(suiteName: \(name)) returned nil")
        }
        self.suiteName = name
        self.defaults = defaults
    }

    /// 領域とその plist を消す。何度呼んでもよい。
    public func remove() {
        Self.remove(suiteName: suiteName)
    }

    /// 名前だけを持つ閉包から使う。接頭辞 `stacknest-test.` で始まらない名前は本物の設定を消しうるので止める。
    public static func remove(suiteName: String) {
        precondition(suiteName.hasPrefix(prefix) && suiteName.count > prefix.count && !suiteName.contains("/"),
                     "TemporaryDefaults.remove refuses non-test suite \(suiteName)")
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        CFPreferencesAppSynchronize(suiteName as CFString)
        let plist = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Preferences", isDirectory: true)
            .appendingPathComponent("\(suiteName).plist", isDirectory: false)
        // Missing file is fine (never written, or already removed).
        try? FileManager.default.removeItem(at: plist)
        CFPreferencesAppSynchronize(suiteName as CFString)
    }
}
