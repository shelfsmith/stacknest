// SPDX-License-Identifier: MIT
import Foundation

/// 起動時に復元するライブラリを、まだ開いている途中かを見分ける。
///
/// 途中とみなすのは、`begin()` から、`expect(_:)` で伝えた URL がすべて `settled(_:)` になるまで。
/// 開き終わりの知らせが来なくても、`begin()` から `limit` が過ぎれば終わりとみなす（タイマーは置かず、読むときに比べる）。
@MainActor
public final class StartupRestoreTracker {
    public static let shared = StartupRestoreTracker()

    private let limit: Duration
    private let now: () -> ContinuousClock.Instant
    private var startedAt: ContinuousClock.Instant?
    /// 復元する予定のライブラリのパス。予定がまだ決まっていなければ nil。
    private var expected: Set<String>?
    /// 開く試みが終わったライブラリのパス。OS が窓を先に復元すると、予定が決まる前や `begin()` の前に終わることがある。
    private var finished: Set<String> = []

    public init(limit: Duration = .seconds(20), now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.limit = limit
        self.now = now
    }

    /// 起動の始まり。頼みを受ける口を立てる前に呼ぶ。
    public func begin() { startedAt = now() }

    /// 復元する URL を伝える。空なら、復元はすぐ終わる。
    public func expect(_ urls: [URL]) { expected = Set(urls.map(Self.key)) }

    /// そのライブラリを開く試みが終わった（開けた・開けなかった・取りやめた）。
    public func settled(_ url: URL) {
        // Nothing to record once the restore is over. A library may also settle before `begin()`: keep that one.
        guard startedAt == nil || isRestoring else { return }
        finished.insert(Self.key(url))
    }

    /// 復元の途中か。`begin()` の前は false。
    public var isRestoring: Bool {
        guard let startedAt, now() - startedAt < limit else { return false }
        guard let expected else { return true }
        return !expected.isSubset(of: finished)
    }

    private static func key(_ url: URL) -> String { url.standardizedFileURL.path }
}
