// SPDX-License-Identifier: MIT
import Testing
import StackNestTestSupport
import Foundation
@testable import AppCore

@Suite("ServerPreferences autoStartSharing")
struct ServerPreferencesAutoStartTests {
    private func suite() -> TemporaryDefaults { TemporaryDefaults("autostart") }

    @Test func defaultsFalse() {
        let temp = suite()
        defer { temp.remove() }
        #expect(ServerPreferences.autoStartSharingOnLaunch(defaults: temp.defaults) == false)
    }
    @Test func setAndGet() {
        let temp = suite()
        defer { temp.remove() }
        let d = temp.defaults
        ServerPreferences.setAutoStartSharingOnLaunch(true, defaults: d)
        #expect(ServerPreferences.autoStartSharingOnLaunch(defaults: d) == true)
        ServerPreferences.setAutoStartSharingOnLaunch(false, defaults: d)
        #expect(ServerPreferences.autoStartSharingOnLaunch(defaults: d) == false)
    }
}
