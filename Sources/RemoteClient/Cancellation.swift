// SPDX-License-Identifier: MIT
import Foundation

/// G74: 取り消しの判定を 1 か所に集める。
/// 呼び手ごとに `CancellationError`・`RemoteClientError.cancelled`・`URLError(.cancelled)` を
/// 別々に見ていたため、取り消しが「本を開けませんでした」などの失敗の表示に化ける経路があった。
public enum Cancellation {
    /// CancellationError・RemoteClientError.cancelled・URLError(.cancelled) なら true。
    /// 呼んだ側の Task.isCancelled は呼び手が `|| Task.isCancelled` で足す。
    public static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let e = error as? RemoteClientError { return e == .cancelled }
        if let e = error as? URLError { return e.code == .cancelled }
        return false
    }
}
