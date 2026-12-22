// SPDX-License-Identifier: MIT
import LibraryServer
import Testing
@testable import StackNest

/// 共有サーバと 127.0.0.1 の口は、順番待ちを 1 組だけ使う。
@Suite("App-side request load wiring")
struct SharedRequestLoadTests {
    @Test @MainActor func serverControllerInjectsTheSharedQueue() {
        #expect(ServerController.shared.loadControl === SharedRequestLoad.shared)
    }

    @Test @MainActor func localControlControllerInjectsTheSharedQueue() {
        #expect(LocalControlController.shared.loadControl === SharedRequestLoad.shared)
    }
}
