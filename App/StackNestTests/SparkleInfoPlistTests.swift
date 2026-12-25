// SPDX-License-Identifier: MIT
import Foundation
import Testing
@testable import StackNest

/// G69: Sparkle の更新の設定が、配る app の Info.plist に入っていることを確かめる。
///
/// 試験はホストの app の中で走るので、`StackNestAppDelegate` の bundle が
/// StackNest.app そのものになる（`Bundle.main` と同じだが、ホストに依らない形で引く）。
@Suite struct SparkleInfoPlistTests {
    private var info: [String: Any] {
        Bundle(for: StackNestAppDelegate.self).infoDictionary ?? [:]
    }

    @Test func hostBundleIsTheApp() {
        #expect(Bundle(for: StackNestAppDelegate.self).bundleIdentifier == "app.shelfsmith.stacknest")
    }

    @Test func feedURLPointsAtTheLatestReleaseAppcast() {
        #expect(info["SUFeedURL"] as? String
            == "https://github.com/shelfsmith/stacknest/releases/latest/download/appcast.xml")
    }

    @Test func publicEDKeyIsA32ByteBase64Key() throws {
        let key = try #require(info["SUPublicEDKey"] as? String)
        let data = try #require(Data(base64Encoded: key))
        #expect(data.count == 32)
    }

    @Test func signatureAndFeedChecksAreRequired() {
        #expect(info["SUVerifyUpdateBeforeExtraction"] as? Bool == true)
        #expect(info["SURequireSignedFeed"] as? Bool == true)
        #expect((info["SUSignedFeedFailureExpirationInterval"] as? NSNumber)?.intValue == 0)
    }

    @Test func checksAutomaticallyButDoesNotInstallSilently() {
        #expect(info["SUEnableAutomaticChecks"] as? Bool == true)
        #expect(info["SUAllowsAutomaticUpdates"] as? Bool == false)
        #expect(info["SUAllowsPackageUpdates"] as? Bool == false)
        #expect(info["SUEnableSystemProfiling"] as? Bool == false)
        #expect(info["SUEnableJavaScript"] as? Bool == false)
    }

    @Test func xpcServicesAndFeedBundleIDCheckAreNotEnabled() {
        #expect(info["SUEnableInstallerLauncherService"] == nil)
        #expect(info["SUEnableDownloaderService"] == nil)
        #expect(info["SURequireFeedBundleIdentifier"] == nil)
    }
}
