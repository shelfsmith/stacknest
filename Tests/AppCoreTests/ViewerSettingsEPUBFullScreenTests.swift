// SPDX-License-Identifier: MIT
import Foundation
import Testing
import StackNestTestSupport
@testable import AppCore

@Suite("G51: EPUB を全画面で開く設定")
struct ViewerSettingsEPUBFullScreenTests {
    private func freshDefaults() -> TemporaryDefaults { TemporaryDefaults("g51-epub-fullscreen") }
    @Test @MainActor
    func defaultIsOff() {
        let temp = freshDefaults()
        defer { temp.remove() }
        let s = ViewerSettings(defaults: temp.defaults)
        #expect(s.openEPUBFullScreenByDefault == false)
    }
    @Test @MainActor
    func persistsAndReloads() {
        let temp = freshDefaults()
        defer { temp.remove() }
        let ud = temp.defaults
        let s = ViewerSettings(defaults: ud)
        s.openEPUBFullScreenByDefault = true
        #expect(ud.bool(forKey: "viewerOpenEPUBFullScreenByDefault") == true)
        #expect(ViewerSettings(defaults: ud).openEPUBFullScreenByDefault == true)
    }
    @Test @MainActor
    func independentFromImageViewerSetting() {
        let temp = freshDefaults()
        defer { temp.remove() }
        let ud = temp.defaults
        let s = ViewerSettings(defaults: ud)
        s.openFullScreenByDefault = true
        #expect(s.openEPUBFullScreenByDefault == false)
    }
}
