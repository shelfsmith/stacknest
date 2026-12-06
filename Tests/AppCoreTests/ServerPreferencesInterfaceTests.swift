// SPDX-License-Identifier: MIT
import Testing
import StackNestTestSupport
import Foundation
@testable import AppCore

@Suite("ServerPreferences preferredHostIP")
struct ServerPreferencesHostIPTests {
    private func freshDefaults() -> TemporaryDefaults { TemporaryDefaults("test.prefHostIP") }
    @Test func defaultsToNil() {
        let temp = freshDefaults()
        defer { temp.remove() }
        #expect(ServerPreferences.preferredHostIP(defaults: temp.defaults) == nil)
    }
    @Test func roundTrips() {
        let temp = freshDefaults()
        defer { temp.remove() }
        let d = temp.defaults
        ServerPreferences.setPreferredHostIP("192.168.1.5", defaults: d)
        #expect(ServerPreferences.preferredHostIP(defaults: d) == "192.168.1.5")
        ServerPreferences.setPreferredHostIP(nil, defaults: d)
        #expect(ServerPreferences.preferredHostIP(defaults: d) == nil)
    }
}
