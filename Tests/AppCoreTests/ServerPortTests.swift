import Testing
import StackNestTestSupport
import Foundation
@testable import AppCore

@Suite struct ServerPortTests {
    private func freshDefaults(_ name: String) -> TemporaryDefaults { TemporaryDefaults(name) }
    @Test func randomPortInRangeAndNotBlocked() {
        for _ in 0..<500 {
            let p = ServerPreferences.randomPort()
            #expect((1024...65535).contains(p))
            #expect(!ServerPreferences.blockedPorts.contains(p))
        }
    }
    @Test func portPersistsRandomOnFirstAccess() {
        let temp = freshDefaults("port.first")
        defer { temp.remove() }
        let d = temp.defaults
        let p1 = ServerPreferences.port(defaults: d)
        #expect((1024...65535).contains(p1))
        #expect(p1 != 8723)
        let p2 = ServerPreferences.port(defaults: d)
        #expect(p2 == p1)
    }
    @Test func storedPortRespected() {
        let temp = freshDefaults("port.stored")
        defer { temp.remove() }
        let d = temp.defaults
        ServerPreferences.setPort(40000, defaults: d)
        #expect(ServerPreferences.port(defaults: d) == 40000)
    }
    @Test func manualSetPortUnrestricted() {
        let temp = freshDefaults("port.manual")
        defer { temp.remove() }
        let d = temp.defaults
        ServerPreferences.setPort(80, defaults: d)
        #expect(ServerPreferences.port(defaults: d) == 80)
    }
}
