// SPDX-License-Identifier: MIT
import Testing
import Foundation
@testable import AppCore

/// 「ローカルコントロールを許可」の既定を決める一度だけの移行。使い捨ての UserDefaults の suite だけを使う。
@Suite("Local automation default migration")
struct LocalAutomationMigrationTests {
    /// 試験ごとに別の suite を作り、終わったらその suite だけを消す。
    private func withSuite(_ body: (UserDefaults) throws -> Void) rethrows {
        let name = "stacknest-test-local-automation-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    @Test func unsetWithExistingTokenBecomesEnabled() {
        withSuite { d in
            d.set("existing-token", forKey: "local_control_token")
            ServerPreferences.migrateLocalAutomationDefault(defaults: d)
            #expect(d.object(forKey: "local_automation_enabled") as? Bool == true)
            #expect(ServerPreferences.localAutomationEnabled(defaults: d))
        }
    }

    @Test func unsetWithoutTokenBecomesDisabled() {
        withSuite { d in
            ServerPreferences.migrateLocalAutomationDefault(defaults: d)
            #expect(d.object(forKey: "local_automation_enabled") as? Bool == false)
            #expect(!ServerPreferences.localAutomationEnabled(defaults: d))
            // 鍵を作らない（保存値を増やさない）。
            #expect(d.object(forKey: "local_control_token") == nil)
        }
    }

    @Test(arguments: [true, false])
    func explicitValueIsKept(_ value: Bool) {
        withSuite { d in
            d.set(value, forKey: "local_automation_enabled")
            ServerPreferences.migrateLocalAutomationDefault(defaults: d)
            #expect(d.object(forKey: "local_automation_enabled") as? Bool == value)
        }
        withSuite { d in
            d.set(value, forKey: "local_automation_enabled")
            d.set("existing-token", forKey: "local_control_token")
            ServerPreferences.migrateLocalAutomationDefault(defaults: d)
            #expect(d.object(forKey: "local_automation_enabled") as? Bool == value)
        }
    }

    @Test func secondRunDoesNothing() {
        withSuite { d in
            d.set("existing-token", forKey: "local_control_token")
            ServerPreferences.migrateLocalAutomationDefault(defaults: d)
            d.removeObject(forKey: "local_automation_enabled")
            ServerPreferences.migrateLocalAutomationDefault(defaults: d)
            #expect(d.object(forKey: "local_automation_enabled") == nil)
            // 移行の後の未設定は無効。
            #expect(!ServerPreferences.localAutomationEnabled(defaults: d))
        }
    }

    @Test func unsetIsDisabled() {
        withSuite { d in
            #expect(!ServerPreferences.localAutomationEnabled(defaults: d))
        }
    }
}
