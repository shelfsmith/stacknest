// SPDX-License-Identifier: MIT
import LibraryServer

/// 重い要求の順番待ちの、プロセスで唯一の組。共有サーバ（`ServerController`）と 127.0.0.1 の口
/// （`LocalControlController`）は別の `LibraryServerCore` だが同じ書庫の DB を読むので、両方がこれを注入する。
enum SharedRequestLoad {
    static let shared = RequestLoadControl()
}
