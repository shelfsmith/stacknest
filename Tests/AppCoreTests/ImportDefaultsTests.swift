// SPDX-License-Identifier: MIT
import Testing
import StackNestTestSupport
import Foundation
@testable import AppCore

@Suite("ImportDefaults")
struct ImportDefaultsTests {
    private func suite() -> TemporaryDefaults { TemporaryDefaults("import-defaults") }
    @Test func globalDefaults() {
        let temp = suite()
        defer { temp.remove() }
        let d = temp.defaults
        #expect(ImportDefaults.globalAutoClassify(defaults: d) == true)
        #expect(ImportDefaults.globalThickThreshold(defaults: d) == 20)
        ImportDefaults.setGlobalAutoClassify(false, defaults: d)
        ImportDefaults.setGlobalThickThreshold(40, defaults: d)
        #expect(ImportDefaults.globalAutoClassify(defaults: d) == false)
        #expect(ImportDefaults.globalThickThreshold(defaults: d) == 40)
    }
    @Test func effectivePrefersOverride() {
        let temp = suite()
        defer { temp.remove() }
        let d = temp.defaults
        ImportDefaults.setGlobalAutoClassify(true, defaults: d); ImportDefaults.setGlobalThickThreshold(20, defaults: d)
        #expect(ImportDefaults.effectiveAutoClassify(override: false, defaults: d) == false)
        #expect(ImportDefaults.effectiveAutoClassify(override: nil, defaults: d) == true)
        #expect(ImportDefaults.effectiveThickThreshold(override: 50, defaults: d) == 50)
        #expect(ImportDefaults.effectiveThickThreshold(override: nil, defaults: d) == 20)
    }
    @Test func thresholdClamped() {
        let temp = suite()
        defer { temp.remove() }
        let d = temp.defaults; ImportDefaults.setGlobalThickThreshold(999, defaults: d)
        #expect(ImportDefaults.globalThickThreshold(defaults: d) == 100)
    }

    @Test("G54-S4: EPUB の題名を使う設定の既定は false")
    func preferEPUBTitleDefaultsToFalse() {
        let temp = TemporaryDefaults("g54s4")
        defer { temp.remove() }
        let suite = temp.defaults
        #expect(ImportDefaults.globalPreferEPUBTitle(defaults: suite) == false)
    }

    @Test("G54-S4: 全体の設定が永続化される")
    func preferEPUBTitlePersists() {
        let temp = TemporaryDefaults("g54s4-persist")
        defer { temp.remove() }
        let suite = temp.defaults
        ImportDefaults.setGlobalPreferEPUBTitle(true, defaults: suite)
        #expect(ImportDefaults.globalPreferEPUBTitle(defaults: suite) == true)
        ImportDefaults.setGlobalPreferEPUBTitle(false, defaults: suite)
        #expect(ImportDefaults.globalPreferEPUBTitle(defaults: suite) == false)
    }

    @Test("G54-S4: 庫ごとの上書きが全体より優先される")
    func preferEPUBTitleOverrideWins() {
        let temp = TemporaryDefaults("g54s4-override")
        defer { temp.remove() }
        let suite = temp.defaults
        ImportDefaults.setGlobalPreferEPUBTitle(false, defaults: suite)
        #expect(ImportDefaults.effectivePreferEPUBTitle(override: true, defaults: suite) == true)
        #expect(ImportDefaults.effectivePreferEPUBTitle(override: nil, defaults: suite) == false)
    }
}
