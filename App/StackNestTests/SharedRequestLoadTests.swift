// SPDX-License-Identifier: MIT
import Foundation
import LibraryServer
import Testing
@testable import StackNest

/// 共有サーバと 127.0.0.1 の口は、順番待ちを 1 組だけ使う。
/// 渡し忘れると core が自前の組を作るので、組み上がった core を見る（口は開かない）。
@Suite("App-side request load wiring")
@MainActor
struct SharedRequestLoadTests {
    private let config = LibraryServerConfig(port: 0, token: "R")

    @Test func serverControllerInjectsTheSharedQueue() {
        #expect(ServerController.shared.makeCore(config: config).loadControl === SharedRequestLoad.shared)
    }

    @Test func localControlControllerInjectsTheSharedQueue() {
        #expect(LocalControlController.shared.makeCore(config: config).loadControl === SharedRequestLoad.shared)
    }
}
