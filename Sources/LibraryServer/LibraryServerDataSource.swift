// SPDX-License-Identifier: MIT
import Foundation
import LibraryStore
import AppCore

/// 配信対象の 1 ライブラリ。Database（GRDB 直列化）への参照を保持する。
/// Sendable 根拠: `Database` は LibraryStore 側で `@unchecked Sendable` 宣言済み
/// （可変状態は init/close のみで触れ、全アクセスは GRDB DatabaseQueue が直列化する）。
public struct ServedLibrary: Sendable {
    public let uuid: String           // library_settings の library_uuid 由来
    public let name: String           // 表示名（バンドル名）
    public let bundleURL: URL
    public let db: Database
    /// 作った時点の lock_password_hash の有無。G62: スナップショット上の値は情報として残すだけで、施錠の門には使わない。
    /// ただし `LibraryResolver.resolve` が返すコピーでは、そのリクエストで DB から読んだ判定に差し替わっている
    /// （`withLockState`）。`POST …/viewer-token` の `if lib.isLocked` はこの判定を使っており、正しい。
    public let isLocked: Bool
    public init(uuid: String, name: String, bundleURL: URL, db: Database, isLocked: Bool) {
        self.uuid = uuid
        self.name = name
        self.bundleURL = bundleURL
        self.db = db
        self.isLocked = isLocked
    }

    /// G62（spec §6.2）: 施錠の世代（`lock_password_hash`）を DB から 1 回読む。施錠していなければ nil。
    /// **DB が閉じていれば投げる**（`currentLockCredential()` のように nil＝「施錠なし」に化けない）。
    /// 施錠の門（`LibraryResolver.resolve`・`GET /libraries`・EventHub の丸め）はこれだけで判定する。
    public func readLockCredential() throws -> String? {
        try db.getLibrarySettingRequiringOpen(key: "lock_password_hash")
    }

    /// G62: `isLocked` だけを差し替えたコピー（`resolve` が DB で判定した結果を返すため）。
    public func withLockState(_ locked: Bool) -> ServedLibrary {
        ServedLibrary(uuid: uuid, name: name, bundleURL: bundleURL, db: db, isLocked: locked)
    }

    /// ロック庫のパスワード照合（headless 可・LibraryLock 再利用）。
    /// G23 (#8): 保存値が旧形式（生 SHA-256）だった場合は、この場で PBKDF2 形式へ書き戻す。
    /// 平文パスワードが手に入るのは解錠の瞬間だけなので、移行できるのはここしかない。
    /// G25d: 現在有効な credential 世代（＝ロックハッシュ）。未施錠なら nil。
    /// トークン検証時に「発行時の世代が今も現行か」を突き合わせるために使う。
    public func currentLockCredential() -> String? {
        (try? db.getLibrarySetting(key: "lock_password_hash")) ?? nil
    }

    /// G25d: 照合に成功した **credential 世代（＝有効なハッシュ）** を返す。`nil` は失敗。
    /// 真偽値ではなく世代を返すのは、発行するトークンを「**どのパスワードで認証したか**」に
    /// 束縛するため。現在値ではなく照合した値を返すこと — 照合中に差し替えられていた場合、
    /// 現在値で束縛すると「知らないパスワードのトークン」を発行してしまう。
    public func verifiedCredential(for password: String) -> String? {
        // G25c: salt/hash は単一 read transaction で読む（世代混在だと正しいパスワードが弾かれる）。
        let pair = (try? db.getLibrarySettings(keys: ["lock_password_hash", "lock_password_salt"])) ?? [:]
        guard let hash = pair["lock_password_hash"], let salt = pair["lock_password_salt"] else { return nil }
        switch LibraryLock.verifyAndUpgrade(password: password, saltHex: salt, against: hash) {
        case .failed:
            return nil
        case .ok(let upgraded):
            // G25c: 照合したのは**開始時に読んだスナップショット** `hash` であって、現行の値とは限らない。
            // 照合中に管理者や別経路がパスワードを変更していた場合、旧パスワードでの成功を返すと
            // **無効になったパスワードに library token を発行する**（認証の fail-open）。
            // 成功を返す前に「照合した hash が今も現行である」ことを確かめる。
            if let upgraded {
                // 移行を試みる。CAS 成功＝照合した hash が現行だった証拠なので、それで確認を兼ねる。
                if (try? db.compareAndSetLibrarySetting(
                        key: "lock_password_hash", expected: hash, newValue: upgraded)) == true {
                    // 移行後の値が以後の有効な世代。
                    return upgraded
                }
                // 拒否（差し替えられた）か書き込み失敗。下の再読みでどちらかを切り分ける
                // ＝書き込み失敗なら現行値は hash のままなので解錠は認める（移行は次回に再試行）。
            }
            return (try? db.getLibrarySetting(key: "lock_password_hash")) == hash ? hash : nil
        }
    }
}

/// 「現在配信すべきライブラリ集合」の供給者。
/// 4.1b で AppState（開いている ∧ オプトイン済み）が実装。テストは Static 実装を使う。
public protocol LibraryServerDataSource: Sendable {
    func servedLibraries() async -> [ServedLibrary]
}

extension LibraryServerDataSource {
    /// 配信中のすべての書庫のバンドルの URL（要求の scope では絞らない）。
    /// パスがライブラリのパッケージの中かを判定する `BookFileGuard` の `servedBundles` に渡す。
    func servedBundleURLs() async -> [URL] {
        await servedLibraries().map(\.bundleURL)
    }
}

/// 固定リストのデータソース（テスト・Docker 将来用の基本実装）。
public struct StaticLibraryDataSource: LibraryServerDataSource {
    private let libraries: [ServedLibrary]
    public init(libraries: [ServedLibrary]) { self.libraries = libraries }
    public func servedLibraries() async -> [ServedLibrary] { libraries }
}
