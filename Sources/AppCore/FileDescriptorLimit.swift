// SPDX-License-Identifier: MIT
import Darwin
import OSLog

/// このプロセスが開けるファイルの数の上限（soft）を上げる。hard は変えず、超えない。下げることもしない。
public enum FileDescriptorLimit {
    private static let logger = Logger(subsystem: "app.shelfsmith.stacknest", category: "FileDescriptorLimit")

    /// 新しい soft の値。上げる必要が無い、または hard のために上げられなければ nil。
    static func target(soft: rlim_t, hard: rlim_t, wanted: rlim_t) -> rlim_t? {
        let target = min(wanted, hard)
        return target > soft ? target : nil
    }

    /// 上限を読めない・変えられないときは、ログに残して false を返す。
    @discardableResult
    public static func raise(to wanted: rlim_t = 1_024) -> Bool {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else {
            let code = errno
            logger.error("Could not read the open file limit (errno \(code, privacy: .public))")
            return false
        }
        guard let target = target(soft: limit.rlim_cur, hard: limit.rlim_max, wanted: wanted) else { return true }
        limit.rlim_cur = target
        guard setrlimit(RLIMIT_NOFILE, &limit) == 0 else {
            let code = errno
            logger.error("Could not raise the open file limit to \(target, privacy: .public) (errno \(code, privacy: .public))")
            return false
        }
        return true
    }
}
