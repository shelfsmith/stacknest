// SPDX-License-Identifier: MIT
import Foundation
import Testing
import StackNestTestSupport

// Each test removes every suite it creates. Total suites in this file stay under ten.
@Suite("G71: TemporaryDefaults")
struct TemporaryDefaultsTests {
    @Test func temporaryDefaultsUsesPrefixAndUUID() {
        let a = TemporaryDefaults("label")
        let b = TemporaryDefaults("label")
        defer { a.remove(); b.remove() }
        #expect(a.suiteName.hasPrefix("stacknest-test.label."))
        #expect(b.suiteName.hasPrefix("stacknest-test.label."))
        #expect(a.suiteName != b.suiteName)
        let uuidPart = String(a.suiteName.dropFirst("stacknest-test.label.".count))
        #expect(UUID(uuidString: uuidPart) != nil)
    }

    @Test func removeClearsTheDomain() {
        let temp = TemporaryDefaults("clear")
        defer { temp.remove() }
        temp.defaults.set("value", forKey: "key")
        CFPreferencesAppSynchronize(temp.suiteName as CFString)
        temp.remove()
        // Do not assert on the plist file: cfprefsd may write it back (spec §4.5).
        #expect(UserDefaults(suiteName: temp.suiteName)?.object(forKey: "key") == nil)
    }

    @Test func removeTwiceIsSafe() {
        let temp = TemporaryDefaults("twice")
        temp.defaults.set(1, forKey: "key")
        temp.remove()
        temp.remove()
        TemporaryDefaults.remove(suiteName: temp.suiteName)
    }

    @Test func removeOneDoesNotTouchAnother() {
        let gone = TemporaryDefaults("pair")
        let kept = TemporaryDefaults("pair")
        defer { gone.remove(); kept.remove() }
        gone.defaults.set("a", forKey: "key")
        kept.defaults.set("b", forKey: "key")
        CFPreferencesAppSynchronize(gone.suiteName as CFString)
        CFPreferencesAppSynchronize(kept.suiteName as CFString)
        gone.remove()
        #expect(UserDefaults(suiteName: kept.suiteName)?.string(forKey: "key") == "b")
    }
}
